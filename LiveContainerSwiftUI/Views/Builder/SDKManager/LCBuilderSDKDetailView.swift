//
//  LCBuilderSDKDetailView.swift
//  LiveContainerSwiftUI
//
//  Detail view for an installed iOS SDK: path & metadata inspection,
//  default SDK selection, `.sdk.zip` export with Share Sheet, per-SDK
//  module cache cleanup, and build-guarded deletion listing affected projects.
//

import SwiftUI
import UIKit

struct LCBuilderSDKDetailView: View {
    @Environment(\.dismiss) private var dismiss

    let sdk: LCInstalledSDK

    private let sdkManager = LCSDKManager.shared
    private let buildManager = LCStudioBuildManager.shared

    @State private var isWorking = false
    @State private var exportedURL: URL?
    @State private var showShareSheet = false
    @State private var showDeleteConfirmation = false
    @State private var affectedProjects: [String] = []
    @State private var statusToast: String?
    @State private var errorMessage: String?

    private var isDefault: Bool {
        sdkManager.defaultSDKVersion == sdk.version
    }

    private var deploymentRangeText: String {
        guard let first = sdk.validDeploymentTargets.first else { return "iOS" }
        guard let last = sdk.validDeploymentTargets.last, last != first else { return "iOS \(first)" }
        return "iOS \(first)–\(last)"
    }

    var body: some View {
        List {
            metadataSection
            actionsSection
            dangerSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle(sdk.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showShareSheet, onDismiss: { exportedURL = nil }) {
            if let exportedURL {
                ActivityViewController(activityItems: [exportedURL])
                    .presentationDetents([.medium, .large])
            }
        }
        .confirmationDialog(
            "Delete \(sdk.displayName)?",
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete SDK", role: .destructive) {
                deleteSDK()
            }
            .disabled(buildManager.isBuilding)
            Button("Cancel", role: .cancel) {}
        } message: {
            let sizeText = sdk.installedBytes.formatted(.byteCount(style: .file))
            if affectedProjects.isEmpty {
                Text("Removes \(sdk.displayName) (\(sizeText)) and its module cache from Studio storage.")
            } else {
                let names = affectedProjects.prefix(5).joined(separator: ", ")
                let extra = affectedProjects.count > 5 ? " and \(affectedProjects.count - 5) more" : ""
                Text("Removes \(sdk.displayName) (\(sizeText)) and its module cache. Affected projects: \(names)\(extra).")
            }
        }
        .alert("SDK Action Failed", item: $errorMessage) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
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
            statusToast = nil
        }
    }

    // MARK: - Sections

    private var metadataSection: some View {
        Section("Metadata & Location") {
            HStack(spacing: 6) {
                if isDefault {
                    LCAgentBadgePill("Default", systemImage: "star.fill", tint: .orange)
                }
                LCAgentBadgePill(
                    sdk.tbdNormalizedForArm64 ? "arm64-ios TBD" : "TBD Raw",
                    systemImage: sdk.tbdNormalizedForArm64 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                    tint: sdk.tbdNormalizedForArm64 ? .green : .orange
                )
                if sdk.hasSwiftTesting {
                    LCAgentBadgePill("Swift Testing", systemImage: "checkmark.diamond", tint: .blue)
                }
            }
            .padding(.vertical, 2)

            LabeledContent("Version", value: "iOS \(sdk.version)")
            LabeledContent("Platform", value: sdk.platformName)
            LabeledContent("Deployment Targets", value: deploymentRangeText)
            LabeledContent("Installed Size", value: sdk.installedBytes.formatted(.byteCount(style: .file)))
            LabeledContent("Source", value: sdk.sourceKind.isEmpty ? "Imported" : sdk.sourceKind)
            LabeledContent("Installed", value: sdk.installedAt.formatted(date: .abbreviated, time: .shortened))

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("SDK Root Path")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Copy") {
                        UIPasteboard.general.string = sdk.rootPath
                        statusToast = "Copied SDK path"
                    }
                    .font(.caption.weight(.semibold))
                }
                Text(sdk.rootPath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 2)
        }
    }

    private var actionsSection: some View {
        Section("Actions") {
            Button {
                sdkManager.setDefaultSDK(sdk.version)
                statusToast = "Default SDK set to iOS \(sdk.version)"
            } label: {
                Label(
                    isDefault ? "Default SDK" : "Set as Default SDK",
                    systemImage: isDefault ? "star.fill" : "star"
                )
            }
            .disabled(isDefault)

            Button {
                exportSDK()
            } label: {
                HStack {
                    Label("Export .sdk.zip Archive", systemImage: "square.and.arrow.up")
                    Spacer()
                    if isWorking {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .disabled(isWorking)

            Button {
                clearCache()
            } label: {
                Label("Clear Module Cache", systemImage: "eraser.line.dashed")
            }
            .disabled(isWorking)
        }
    }

    private var dangerSection: some View {
        Section {
            Button(role: .destructive) {
                affectedProjects = sdkManager.projectsUsingSDK(version: sdk.version).map(\.name)
                showDeleteConfirmation = true
            } label: {
                Label("Delete \(sdk.displayName)", systemImage: "trash")
            }
            .disabled(buildManager.isBuilding || isWorking)
        } footer: {
            if buildManager.isBuilding {
                Text("SDK deletion is disabled while a build is in progress.")
            }
        }
    }

    // MARK: - Async Handlers

    private func exportSDK() {
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                let url = try await sdkManager.exportSDK(version: sdk.version)
                exportedURL = url
                showShareSheet = true
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func clearCache() {
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                let freed = try await sdkManager.clearModuleCache(for: sdk.version)
                statusToast = freed > 0
                    ? "Cleared \(freed.formatted(.byteCount(style: .file))) cache"
                    : "Module cache is already empty"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func deleteSDK() {
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                try await sdkManager.deleteSDK(version: sdk.version)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
