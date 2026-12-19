//
//  LCBuilderSDKsTab.swift
//  LiveContainerSwiftUI
//
//  SDKs tab for LiveContainer Builder: installed iOS SDK list with detail push,
//  direct URL / range-index download with Pause/Resume/Cancel, archive/folder
//  importers, Mac Xcode slice command copy, and built-in iOS SDK catalog.
//

import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct LCBuilderSDKsTab: View {
    let onDismissBuilder: () -> Void

    private let sdkManager = LCSDKManager.shared

    @State private var downloadURLText = ""
    @State private var expectedSHA256Text = ""
    @State private var showArchiveImporter = false
    @State private var showFolderImporter = false
    @State private var showOnlineSDKSheet = false
    @State private var showAppleDownloadsSafari = false
    @State private var copiedSliceScript = false
    @State private var statusToast: String?
    @State private var alertMessage: String?

    private static let appleDownloadsURL = URL(string: "https://developer.apple.com/download/all/")!

    private static let archiveTypes: [UTType] = [
        .zip, .archive, .xzArchive, .tarArchiveCompat, .gzArchive, .tgzArchive
    ]

    private var installedVersions: Set<String> { Set(sdkManager.installedSDKs.map(\.version)) }
    private var isTransferActive: Bool { sdkManager.isImporting || sdkManager.isDownloadPaused || sdkManager.activeDownloadURL != nil }
    private var trimmedDownloadURL: String { downloadURLText.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            List {
                installedSection
                downloadAndImportSection
                catalogSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("SDKs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onDismissBuilder) { Image(systemName: "xmark") }
                        .accessibilityLabel("Close Builder")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { sdkManager.reloadSDKs() } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("Reload Installed SDKs")
                }
            }
            .refreshable { sdkManager.reloadSDKs() }
            .fileImporter(isPresented: $showArchiveImporter, allowedContentTypes: Self.archiveTypes, allowsMultipleSelection: false) {
                handleImport($0, isFolder: false)
            }
            .fileImporter(isPresented: $showFolderImporter, allowedContentTypes: [.folder], allowsMultipleSelection: false) {
                handleImport($0, isFolder: true)
            }
            .sheet(isPresented: $showOnlineSDKSheet) {
                LCBuilderOnlineSDKBrowserSheet(
                    installedVersions: installedVersions,
                    isTransferActive: isTransferActive,
                    onDownload: { candidate in
                        showOnlineSDKSheet = false
                        startOnlineCandidateDownload(candidate)
                    }
                )
            }
            .sheet(isPresented: $showAppleDownloadsSafari) {
                SafariView(url: .constant(Self.appleDownloadsURL)).ignoresSafeArea()
            }
            .alert("SDK Manager", item: $alertMessage) { _ in Button("OK", role: .cancel) {} } message: { Text($0) }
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
            .onAppear { sdkManager.reloadSDKs() }
            .task(id: statusToast) {
                guard statusToast != nil else { return }
                try? await Task.sleep(for: .seconds(2.2))
                statusToast = nil
            }
            .task(id: copiedSliceScript) {
                guard copiedSliceScript else { return }
                try? await Task.sleep(for: .seconds(2.2))
                copiedSliceScript = false
            }
        }
    }

    // MARK: - Sections

    private var installedSection: some View {
        Section("Installed SDKs (\(sdkManager.installedSDKs.count))") {
            if sdkManager.installedSDKs.isEmpty {
                ContentUnavailableView(
                    "No iOS SDKs Installed",
                    systemImage: "shippingbox",
                    description: Text("Download via URL or import a sliced `.sdk.zip` / `.tar.xz` archive or `.sdk` folder.")
                )
                .listRowBackground(Color.clear)
            } else {
                ForEach(sdkManager.installedSDKs) { sdk in
                    NavigationLink { LCBuilderSDKDetailView(sdk: sdk) } label: {
                        sdkRow(sdk: sdk, isDefault: sdk.version == sdkManager.defaultSDKVersion)
                    }
                }
            }
        }
    }

    private var downloadAndImportSection: some View {
        Section {
            Button { showOnlineSDKSheet = true } label: {
                HStack(spacing: 10) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Browse Online SDKs")
                                .font(.subheadline.weight(.semibold))
                            Text(LCSDKManager.defaultOnlineSDKRepos.joined(separator: " · "))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "globe")
                            .foregroundStyle(Color.accentColor)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .disabled(isTransferActive)

            VStack(alignment: .leading, spacing: 8) {
                TextField("https://… or http://mac.local:8000/iPhoneOS27.2.sdk.zip", text: $downloadURLText)
                    .font(.caption.monospaced())
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Expected SHA-256 (Optional)", text: $expectedSHA256Text)
                    .font(.caption.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button(action: startDownload) {
                    Label("Download SDK", systemImage: "arrow.down.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(trimmedDownloadURL.isEmpty || isTransferActive)
            }
            .padding(.vertical, 4)

            if isTransferActive {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(sdkManager.importStatus.isEmpty ? "Downloading & normalizing SDK…" : sdkManager.importStatus)
                            .font(.caption.weight(.medium))
                            .lineLimit(2)
                        Spacer()
                        Text("\(Int((min(max(sdkManager.importProgress, 0), 1) * 100).rounded()))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: min(max(sdkManager.importProgress, 0), 1)).tint(.accentColor)
                    HStack(spacing: 8) {
                        Button {
                            sdkManager.isDownloadPaused ? sdkManager.resumeDownload() : sdkManager.pauseDownload()
                        } label: {
                            Label(sdkManager.isDownloadPaused ? "Resume" : "Pause", systemImage: sdkManager.isDownloadPaused ? "play.fill" : "pause.fill")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered).controlSize(.small)

                        Button(role: .destructive) { sdkManager.cancelImport() } label: {
                            Label("Cancel", systemImage: "xmark").font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered).controlSize(.small)
                    }
                }
                .padding(.vertical, 4)
            }

            Button { showArchiveImporter = true } label: {
                Label("Import .sdk.zip / .tar.xz Archive", systemImage: "doc.zipper")
            }.disabled(isTransferActive)

            Button { showFolderImporter = true } label: {
                Label("Import .sdk Folder", systemImage: "folder.badge.plus")
            }.disabled(isTransferActive)

            Button {
                UIPasteboard.general.string = sdkManager.macSliceScript
                copiedSliceScript = true
                statusToast = "Copied Mac Xcode slice script"
            } label: {
                Label(copiedSliceScript ? "Copied Mac Slice Script" : "Copy Mac Xcode Slice Script", systemImage: copiedSliceScript ? "checkmark.circle.fill" : "terminal")
            }
        } header: {
            Text("Download & Import")
        } footer: {
            Text("Imported SDKs are verified for `libSystem.tbd` and normalized for `arm64-ios` linking automatically.")
        }
    }

    private var catalogSection: some View {
        Section("SDK Catalog") {
            ForEach(LCSDKCatalogEntry.builtInCatalog) { entry in
                let installed = installedVersions.contains(entry.version)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(entry.displayName).font(.subheadline.weight(.semibold))
                        Spacer()
                        LCAgentBadgePill(installed ? "Installed" : "Available", systemImage: installed ? "checkmark.circle.fill" : "arrow.down.circle", tint: installed ? .green : .secondary)
                    }
                    Text("\(entry.xcodeVersionLabel) • ~\(entry.estimatedDownloadMB) MB zip · \(entry.installedSizeMB) MB disk")
                        .font(.caption2).foregroundStyle(.secondary)
                    Text(entry.notes).font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
            Button { showAppleDownloadsSafari = true } label: {
                HStack {
                    Label("Apple Developer Downloads", systemImage: "safari")
                    Spacer()
                    Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func sdkRow(sdk: LCInstalledSDK, isDefault: Bool) -> some View {
        let range = sdk.validDeploymentTargets.first.map { first in
            sdk.validDeploymentTargets.last.map { $0 == first ? "iOS \(first)" : "iOS \(first)–\($0)" } ?? "iOS \(first)"
        } ?? "iOS"
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(sdk.displayName).font(.subheadline.weight(.semibold))
                if isDefault {
                    Image(systemName: "star.fill").font(.caption).foregroundStyle(.orange).accessibilityLabel("Default SDK")
                }
                Spacer()
                Text(sdk.installedBytes.formatted(.byteCount(style: .file))).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text("\(sdk.platformName) • \(range)").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                LCAgentBadgePill(sdk.tbdNormalizedForArm64 ? "arm64-ios TBD" : "TBD Raw", systemImage: sdk.tbdNormalizedForArm64 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill", tint: sdk.tbdNormalizedForArm64 ? .green : .orange)
                if sdk.hasSwiftTesting { LCAgentBadgePill("Swift Testing", systemImage: "checkmark.diamond", tint: .blue) }
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Actions

    private func startDownload() {
        guard let url = URL(string: trimmedDownloadURL) else {
            alertMessage = "Enter a valid HTTP or HTTPS SDK URL."
            return
        }
        let sha = expectedSHA256Text.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                let installed = try await sdkManager.downloadSDK(from: url, expectedSHA256: sha.isEmpty ? nil : sha, progressHandler: nil)
                statusToast = "Installed \(installed.displayName)"
            } catch is CancellationError {
                statusToast = "SDK download cancelled"
            } catch {
                alertMessage = error.localizedDescription
            }
        }
    }

    private func startOnlineCandidateDownload(_ candidate: LCSDKRemoteCandidate) {
        downloadURLText = candidate.downloadURL
        expectedSHA256Text = ""
        guard let url = URL(string: candidate.downloadURL) else {
            alertMessage = "Invalid online SDK download URL."
            return
        }
        Task {
            do {
                let installed = try await sdkManager.downloadSDK(from: url, expectedSHA256: nil, progressHandler: nil)
                statusToast = "Installed \(installed.displayName)"
            } catch is CancellationError {
                statusToast = "SDK download cancelled"
            } catch {
                alertMessage = error.localizedDescription
            }
        }
    }

    private func handleImport(_ result: Result<[URL], Error>, isFolder: Bool) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            Task {
                do {
                    let installed = isFolder ? try await sdkManager.importSDKFolder(from: url) : try await sdkManager.importSDKArchive(from: url)
                    statusToast = "Imported \(installed.displayName)"
                } catch is CancellationError {
                    statusToast = "SDK import cancelled"
                } catch {
                    alertMessage = error.localizedDescription
                }
            }
        case .failure(let error):
            alertMessage = error.localizedDescription
        }
    }
}

// MARK: - Online SDK Browser Sheet

private struct LCBuilderOnlineSDKBrowserSheet: View {
    @Environment(\.dismiss) private var dismiss

    let installedVersions: Set<String>
    let isTransferActive: Bool
    let onDownload: (LCSDKRemoteCandidate) -> Void

    private let sdkManager = LCSDKManager.shared

    @State private var selectedRepo: String = "all"
    @State private var searchText = ""
    @State private var candidates: [LCSDKRemoteCandidate] = []
    @State private var filteredCandidates: [LCSDKRemoteCandidate] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var reloadToken = UUID()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Repository", selection: $selectedRepo) {
                        Text("All Repositories").tag("all")
                        ForEach(LCSDKManager.defaultOnlineSDKRepos, id: \.self) { repo in
                            Text(repo).tag(repo)
                        }
                    }
                    .pickerStyle(.menu)
                }

                if isLoading && candidates.isEmpty {
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Searching GitHub SDK repositories…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 20)
                    }
                    .listRowBackground(Color.clear)
                } else if let errorMessage, candidates.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label("Could Not Load Online SDKs", systemImage: "wifi.exclamationmark")
                        } description: {
                            Text(errorMessage)
                        } actions: {
                            Button("Try Again") {
                                reloadToken = UUID()
                            }
                            .buttonStyle(.glassProminent)
                        }
                    }
                    .listRowBackground(Color.clear)
                } else if filteredCandidates.isEmpty {
                    Section {
                        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            ContentUnavailableView.search(text: searchText)
                        } else {
                            ContentUnavailableView(
                                "No Online SDKs Found",
                                systemImage: "shippingbox",
                                description: Text("Try switching repositories or downloading a custom URL.")
                            )
                        }
                    }
                    .listRowBackground(Color.clear)
                } else {
                    Section("Available Archives (\(filteredCandidates.count))") {
                        ForEach(filteredCandidates) { candidate in
                            LCBuilderOnlineSDKCandidateRow(
                                candidate: candidate,
                                isInstalled: installedVersions.contains(candidate.version),
                                isTransferActive: isTransferActive,
                                onDownload: { onDownload(candidate) }
                            )
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Browse Online SDKs")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Filter by version (e.g. 18.5, 16.5)"
            )
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { reloadToken = UUID() } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(isLoading)
                        .accessibilityLabel("Refresh Online SDKs")
                }
            }
            .refreshable {
                await loadOnlineSDKs()
            }
            .task(id: "\(selectedRepo)|\(reloadToken.uuidString)") {
                await loadOnlineSDKs()
            }
            .onChange(of: searchText) { _, _ in
                recomputeFilteredCandidates()
            }
            .onChange(of: candidates) { _, _ in
                recomputeFilteredCandidates()
            }
        }
    }

    private func loadOnlineSDKs() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let repoArg: String? = selectedRepo == "all" ? nil : selectedRepo
            let results = try await sdkManager.searchOnlineSDKs(query: nil, repo: repoArg)
            candidates = results
            recomputeFilteredCandidates()
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func recomputeFilteredCandidates() {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else {
            filteredCandidates = candidates
            return
        }
        let stripped = trimmed.hasPrefix("ios ")
            ? String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            : trimmed
        filteredCandidates = candidates.filter { item in
            item.version.lowercased().contains(trimmed)
                || (!stripped.isEmpty && item.version.lowercased().contains(stripped))
                || item.filename.lowercased().contains(trimmed)
                || item.sourceRepo.lowercased().contains(trimmed)
                || item.releaseTag.lowercased().contains(trimmed)
        }
    }
}

private struct LCBuilderOnlineSDKCandidateRow: View {
    let candidate: LCSDKRemoteCandidate
    let isInstalled: Bool
    let isTransferActive: Bool
    let onDownload: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("iOS \(candidate.version) SDK")
                            .font(.subheadline.weight(.semibold))
                        if let sizeBytes = candidate.sizeBytes, sizeBytes > 0 {
                            Text(sizeBytes.formatted(.byteCount(style: .file)))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(candidate.filename)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                downloadButton
            }

            HStack(spacing: 6) {
                LCAgentBadgePill(candidate.archiveFormat, systemImage: "doc.zipper", tint: .blue)
                LCAgentBadgePill(candidate.sourceRepo, systemImage: "tray.full", tint: .secondary)
                if isInstalled {
                    LCAgentBadgePill("Installed", systemImage: "checkmark.circle.fill", tint: .green)
                }
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private var downloadButton: some View {
        if isInstalled {
            Button("Reinstall", action: onDownload)
                .font(.caption.weight(.semibold))
                .buttonStyle(.glass)
                .controlSize(.small)
                .disabled(isTransferActive)
        } else {
            Button(action: onDownload) {
                Label("Download", systemImage: "arrow.down.circle.fill")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.glassProminent)
            .controlSize(.small)
            .disabled(isTransferActive)
        }
    }
}
