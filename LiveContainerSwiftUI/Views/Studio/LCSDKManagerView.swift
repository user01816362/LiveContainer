//
//  LCSDKManagerView.swift
//  LiveContainerSwiftUI
//
//  Liquid Glass Multi-SDK Manager for LiveContainer Studio IDE:
//  inspect installed iOS SDKs with arm64-ios .tbd normalization and Swift
//  Testing badges, import .sdk.zip archives or .sdk folders with live progress,
//  copy the Mac Xcode SDK slice command, and browse the iOS SDK catalog with
//  Apple Developer Downloads access.
//

import SwiftUI
import UniformTypeIdentifiers
import UIKit

private enum LCSDKImportKind {
    case archive
    case folder

    var allowedContentTypes: [UTType] {
        switch self {
        case .archive: return [.zip, .archive]
        case .folder: return [.folder]
        }
    }
}

struct LCSDKManagerView: View {
    @Environment(\.dismiss) private var dismiss

    var showsDoneButton: Bool = true

    private let sdkManager = LCSDKManager.shared

    @State private var showFileImporter = false
    @State private var activeImportKind: LCSDKImportKind = .archive
    @State private var showAppleDownloadsSafari = false
    @State private var copiedMacSliceScript = false
    @State private var pendingDeleteSDK: LCInstalledSDK?
    @State private var statusToast: String?
    @State private var alertMessage: String?

    private static let appleDownloadsURL = URL(string: "https://developer.apple.com/download/all/")!

    private var installedVersions: Set<String> {
        Set(sdkManager.installedSDKs.map(\.version))
    }

    var body: some View {
        let listContent = List {
            LCSDKInstalledSection(
                installedSDKs: sdkManager.installedSDKs,
                defaultSDKVersion: sdkManager.defaultSDKVersion,
                onSetDefault: { version in
                    sdkManager.setDefaultSDK(version)
                    statusToast = "Default SDK set to iOS \(version)"
                },
                onClearModuleCache: { version in
                    clearModuleCache(version: version)
                },
                onRequestDelete: { sdk in
                    pendingDeleteSDK = sdk
                }
            )

            LCSDKImportSection(
                isImporting: sdkManager.isImporting,
                importStatus: sdkManager.importStatus,
                importProgress: sdkManager.importProgress,
                lastError: sdkManager.lastError,
                copiedMacSliceScript: copiedMacSliceScript,
                onImportArchive: {
                    activeImportKind = .archive
                    showFileImporter = true
                },
                onImportFolder: {
                    activeImportKind = .folder
                    showFileImporter = true
                },
                onCopyMacSliceScript: copyMacSliceScript
            )

            LCSDKCatalogSection(
                entries: LCSDKCatalogEntry.builtInCatalog,
                installedVersions: installedVersions,
                onOpenAppleDownloads: { showAppleDownloadsSafari = true }
            )
        }
        .listStyle(.insetGrouped)
        .navigationTitle("iOS SDK Manager")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    sdkManager.reloadSDKs()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("Reload Installed SDKs")

                if showsDoneButton {
                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .refreshable {
            sdkManager.reloadSDKs()
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: activeImportKind.allowedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            switch activeImportKind {
            case .archive:
                handleArchiveImportResult(result)
            case .folder:
                handleFolderImportResult(result)
            }
        }
        .sheet(isPresented: $showAppleDownloadsSafari) {
            SafariView(url: .constant(Self.appleDownloadsURL))
                .ignoresSafeArea()
        }
        .confirmationDialog(
            "Delete Installed SDK?",
            item: $pendingDeleteSDK,
            titleVisibility: .visible
        ) { sdk in
            Button("Delete \(sdk.displayName)", role: .destructive) {
                deleteSDK(sdk)
            }
            Button("Cancel", role: .cancel) {}
        } message: { sdk in
            Text("This removes \(sdk.displayName) (\(sdk.installedBytes.formatted(.byteCount(style: .file)))) and its module caches from LiveContainer Studio storage.")
        }
        .alert("SDK Manager", item: $alertMessage) { _ in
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
                    .padding(.bottom, 16)
                    .transition(.opacity)
            }
        }
        .onAppear {
            sdkManager.reloadSDKs()
        }
        .task(id: statusToast) {
            guard statusToast != nil else { return }
            try? await Task.sleep(for: .seconds(2.2))
            statusToast = nil
        }
        .task(id: copiedMacSliceScript) {
            guard copiedMacSliceScript else { return }
            try? await Task.sleep(for: .seconds(2.2))
            copiedMacSliceScript = false
        }

        if showsDoneButton {
            NavigationStack {
                listContent
            }
        } else {
            listContent
        }
    }

    // MARK: - Actions

    private func handleArchiveImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let sourceURL = urls.first else { return }
            Task {
                let didAccess = sourceURL.startAccessingSecurityScopedResource()
                defer {
                    if didAccess { sourceURL.stopAccessingSecurityScopedResource() }
                }
                do {
                    let installed = try await sdkManager.importSDKArchive(from: sourceURL)
                    statusToast = "Imported \(installed.displayName)"
                } catch {
                    alertMessage = error.localizedDescription
                }
            }
        case .failure(let error):
            alertMessage = error.localizedDescription
        }
    }

    private func handleFolderImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let sourceURL = urls.first else { return }
            Task {
                let didAccess = sourceURL.startAccessingSecurityScopedResource()
                defer {
                    if didAccess { sourceURL.stopAccessingSecurityScopedResource() }
                }
                do {
                    let installed = try await sdkManager.importSDKFolder(from: sourceURL)
                    statusToast = "Imported \(installed.displayName)"
                } catch {
                    alertMessage = error.localizedDescription
                }
            }
        case .failure(let error):
            alertMessage = error.localizedDescription
        }
    }

    private func clearModuleCache(version: String) {
        Task {
            do {
                let freedBytes = try await sdkManager.clearModuleCache(for: version)
                if freedBytes > 0 {
                    statusToast = "Cleared \(freedBytes.formatted(.byteCount(style: .file))) cache for iOS \(version)"
                } else {
                    statusToast = "Module cache for iOS \(version) is already empty"
                }
            } catch {
                alertMessage = error.localizedDescription
            }
        }
    }

    private func deleteSDK(_ sdk: LCInstalledSDK) {
        Task {
            do {
                try await sdkManager.deleteSDK(version: sdk.version)
                statusToast = "Deleted \(sdk.displayName)"
            } catch {
                alertMessage = error.localizedDescription
            }
        }
    }

    private func copyMacSliceScript() {
        UIPasteboard.general.string = sdkManager.macSliceScript
        copiedMacSliceScript = true
        statusToast = "Copied Mac Xcode SDK slice command"
    }
}

// MARK: - Section 1: Installed SDKs

private struct LCSDKInstalledSection: View {
    let installedSDKs: [LCInstalledSDK]
    let defaultSDKVersion: String
    let onSetDefault: (String) -> Void
    let onClearModuleCache: (String) -> Void
    let onRequestDelete: (LCInstalledSDK) -> Void

    var body: some View {
        Section {
            if installedSDKs.isEmpty {
                ContentUnavailableView(
                    "No iOS SDKs Installed",
                    systemImage: "cpu",
                    description: Text("Import a sliced .sdk.zip archive or .sdk folder from Xcode to compile Swift and Objective-C directly on-device.")
                )
                .listRowBackground(Color.clear)
            } else {
                ForEach(installedSDKs) { sdk in
                    LCSDKInstalledRow(
                        displayName: sdk.displayName,
                        version: sdk.version,
                        platformName: sdk.platformName,
                        deploymentRangeText: deploymentRange(for: sdk.validDeploymentTargets),
                        tbdNormalizedForArm64: sdk.tbdNormalizedForArm64,
                        hasSwiftTesting: sdk.hasSwiftTesting,
                        formattedSize: sdk.installedBytes.formatted(.byteCount(style: .file)),
                        sourceKind: sdk.sourceKind,
                        isDefault: sdk.version == defaultSDKVersion
                    )
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            onRequestDelete(sdk)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }

                        Button {
                            onClearModuleCache(sdk.version)
                        } label: {
                            Label("Clear Cache", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .tint(.orange)
                    }
                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                        if sdk.version != defaultSDKVersion {
                            Button {
                                onSetDefault(sdk.version)
                            } label: {
                                Label("Set Default", systemImage: "star.fill")
                            }
                            .tint(.yellow)
                        }
                    }
                    .contextMenu {
                        if sdk.version != defaultSDKVersion {
                            Button {
                                onSetDefault(sdk.version)
                            } label: {
                                Label("Set as Default SDK", systemImage: "star.fill")
                            }
                        }

                        Button {
                            onClearModuleCache(sdk.version)
                        } label: {
                            Label("Clear Module Cache", systemImage: "arrow.triangle.2.circlepath")
                        }

                        Divider()

                        Button(role: .destructive) {
                            onRequestDelete(sdk)
                        } label: {
                            Label("Delete SDK", systemImage: "trash")
                        }
                    }
                }
            }
        } header: {
            Text("Installed SDKs (\(installedSDKs.count))")
        } footer: {
            if !installedSDKs.isEmpty {
                Text("Swipe or press and hold an SDK to set it as default, clear its Clang/Swift module cache, or delete it.")
            }
        }
    }

    private func deploymentRange(for targets: [String]) -> String {
        guard let first = targets.first else { return "iOS" }
        guard let last = targets.last, last != first else { return "iOS \(first)" }
        return "iOS \(first)–\(last)"
    }
}

private struct LCSDKInstalledRow: View {
    let displayName: String
    let version: String
    let platformName: String
    let deploymentRangeText: String
    let tbdNormalizedForArm64: Bool
    let hasSwiftTesting: Bool
    let formattedSize: String
    let sourceKind: String
    let isDefault: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)

                if isDefault {
                    Image(systemName: "star.fill")
                        .font(.caption)
                        .foregroundStyle(.yellow)
                        .accessibilityLabel("Default SDK")
                }

                Spacer(minLength: 4)

                Text(formattedSize)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Label(platformName, systemImage: "iphone")
                Label(deploymentRangeText, systemImage: "arrow.up.right.square")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                if tbdNormalizedForArm64 {
                    LCAgentBadgePill("arm64-ios TBD", systemImage: "checkmark.circle.fill", tint: .green)
                } else {
                    LCAgentBadgePill("TBD Raw", systemImage: "exclamationmark.triangle.fill", tint: .orange)
                }

                if hasSwiftTesting {
                    LCAgentBadgePill("Swift Testing", systemImage: "checkmark.diamond", tint: .blue)
                }

                if !sourceKind.isEmpty {
                    LCAgentBadgePill(sourceKind, tint: .secondary)
                }
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(displayName)\(isDefault ? ", Default" : ""), \(platformName), \(deploymentRangeText), \(formattedSize)"
        )
    }
}

// MARK: - Section 2: Import SDK

private struct LCSDKImportSection: View {
    let isImporting: Bool
    let importStatus: String
    let importProgress: Double
    let lastError: String?
    let copiedMacSliceScript: Bool
    let onImportArchive: () -> Void
    let onImportFolder: () -> Void
    let onCopyMacSliceScript: () -> Void

    var body: some View {
        Section {
            if isImporting {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(importStatus.isEmpty ? "Importing & normalizing .tbd stubs…" : importStatus)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                    }

                    ProgressView(value: min(max(importProgress, 0), 1))
                        .tint(.accentColor)

                    Text("\(Int((min(max(importProgress, 0), 1) * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            Button(action: onImportArchive) {
                Label("Import .sdk.zip Archive", systemImage: "doc.zipper")
            }
            .disabled(isImporting)
            .accessibilityHint("Imports a zipped iPhoneOS .sdk archive and automatically normalizes arm64e TBD stubs for arm64 linking.")

            Button(action: onImportFolder) {
                Label("Import .sdk Folder", systemImage: "folder.badge.plus")
            }
            .disabled(isImporting)
            .accessibilityHint("Imports an extracted iPhoneOS .sdk directory from Files.")

            Button(action: onCopyMacSliceScript) {
                HStack(spacing: 8) {
                    Image(systemName: copiedMacSliceScript ? "checkmark.circle.fill" : "terminal")
                        .foregroundStyle(copiedMacSliceScript ? AnyShapeStyle(.green) : AnyShapeStyle(.tint))
                        .accessibilityHidden(true)
                    Text(copiedMacSliceScript ? "Copied Mac Slice Command" : "Copy Mac Xcode SDK Slice Command")
                }
            }
            .accessibilityHint("Copies a shell command to create a compact iPhoneOS .sdk.zip directly from your Mac's Xcode installation.")

            if let lastError, !lastError.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .foregroundStyle(.red)
                        .accessibilityHidden(true)
                    Text(lastError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Import SDK")
        } footer: {
            Text("Imported SDKs are verified for `libSystem.tbd` and normalized with `LCTBDTransformer` so Xcode 26/27 `arm64e.x1-ios` stubs link cleanly on `arm64-ios`.")
        }
    }
}

// MARK: - Section 3: iOS SDK Catalog

private struct LCSDKCatalogSection: View {
    let entries: [LCSDKCatalogEntry]
    let installedVersions: Set<String>
    let onOpenAppleDownloads: () -> Void

    var body: some View {
        Section {
            ForEach(entries) { entry in
                LCSDKCatalogRow(
                    displayName: entry.displayName,
                    xcodeVersionLabel: entry.xcodeVersionLabel,
                    minimumDeploymentTarget: entry.minimumDeploymentTarget,
                    estimatedDownloadMB: entry.estimatedDownloadMB,
                    installedSizeMB: entry.installedSizeMB,
                    supportsSwiftTesting: entry.supportsSwiftTesting,
                    notes: entry.notes,
                    isInstalled: installedVersions.contains(entry.version)
                )
            }

            Button(action: onOpenAppleDownloads) {
                HStack {
                    Label("Apple Developer Downloads", systemImage: "safari")
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityHint("Opens developer.apple.com/download/all/ so you can obtain official Xcode SDKs directly from Apple.")
        } header: {
            Text("iOS SDK Catalog")
        } footer: {
            Text("LiveContainer Studio never redistributes Apple SDK binaries. Obtain Xcode from Apple Developer Downloads and slice the iPhoneOS SDK on your Mac using the command above.")
        }
    }
}

private struct LCSDKCatalogRow: View {
    let displayName: String
    let xcodeVersionLabel: String
    let minimumDeploymentTarget: String
    let estimatedDownloadMB: Int
    let installedSizeMB: Int
    let supportsSwiftTesting: Bool
    let notes: String
    let isInstalled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(displayName)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 4)
                LCAgentBadgePill(
                    isInstalled ? "Installed" : "Not Installed",
                    systemImage: isInstalled ? "checkmark.circle.fill" : "arrow.down.circle",
                    tint: isInstalled ? .green : .secondary
                )
            }

            HStack(spacing: 10) {
                Label(xcodeVersionLabel, systemImage: "hammer")
                Label("Min iOS \(minimumDeploymentTarget)", systemImage: "iphone")
                Label("~\(estimatedDownloadMB) MB zip / \(installedSizeMB) MB disk", systemImage: "internaldrive")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)

            if supportsSwiftTesting {
                LCAgentBadgePill("Swift Testing", systemImage: "checkmark.diamond", tint: .blue)
            }

            Text(notes)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}
