//
//  LCBuilderToolchainSection.swift
//  LiveContainerSwiftUI
//
//  On-Device Compiler (LCToolchain) manager & Toolchain backend configuration
//  sections for Builder Settings: embedded/downloaded/custom status & capability
//  badges, GitHub Releases 1-tap download, URL download sheet, local archive
//  import, P12 re-signing, verification, deletion, plus Auto / On-Device /
//  Remote Mac / Custom backend picker, Keychain-backed remote auth token,
//  inline connection test banner, and Mac companion script copy.
//

import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct LCBuilderToolchainSection: View {
    let projectId: String?
    let projectName: String
    @Binding var settings: LCStudioBuildSettings
    let onPersistSettings: () -> Void

    private let buildManager = LCStudioBuildManager.shared
    private let toolchainManager = LCToolchainManager.shared
    private let sdkManager = LCSDKManager.shared
    private let prefs = LCBuilderGlobalPreferences.shared

    // On-Device Toolchain UI State
    @State private var showDownloadURLSheet = false
    @State private var customDownloadURLInput = ""
    @State private var customDownloadSHA256Input = ""
    @State private var showArchiveImporter = false
    @State private var showDeleteConfirm = false
    @State private var isResigning = false
    @State private var toolchainFeedbackMessage: String?
    @State private var toolchainAlertMessage: String?
    @State private var hasCheckedReleases = false

    // Remote Builder UI State
    @State private var remoteTokenInput = ""
    @State private var revealToken = false
    @State private var hasStoredToken = false
    @State private var maskedTokenPreview: String?
    @State private var showClearTokenConfirm = false
    @State private var isTesting = false
    @State private var testResult: LCRemoteBuilderTestResult?
    @State private var testErrorMessage: String?
    @State private var copiedCompanion = false

    private static let archiveTypes: [UTType] = [
        .zip, .archive, .xzArchive, .tarArchiveCompat, .gzArchive, .tgzArchive
    ]

    private var trimmedRemoteURL: String { settings.remoteBuilderURL.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var urlValidationError: String? { trimmedRemoteURL.isEmpty ? nil : LCAgentEndpointValidator.validationMessage(for: trimmedRemoteURL) }
    private var trimmedCustomToolchainInput: String { prefs.customToolchainURL.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isCustomLocalPath: Bool { trimmedCustomToolchainInput.hasPrefix("/") }
    private var customURLValidationError: String? {
        guard !trimmedCustomToolchainInput.isEmpty, !isCustomLocalPath else { return nil }
        return LCAgentEndpointValidator.validationMessage(for: trimmedCustomToolchainInput)
    }
    private var sanitizedTokenInput: String { LCAgentKeychain.sanitizeSecret(remoteTokenInput) }
    private var customToolchainURLBinding: Binding<String> { Binding(get: { prefs.customToolchainURL }, set: { prefs.customToolchainURL = $0 }) }
    private var isToolchainTransferActive: Bool { toolchainManager.isDownloading || toolchainManager.isDownloadPaused }
    private var customToolchainPathForInspection: String? {
        guard settings.preferredBackend == .custom else { return nil }
        let trimmed = prefs.customToolchainURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("://") else { return nil }
        return trimmed
    }
    private var hasManagedToolchainOnDisk: Bool {
        FileManager.default.fileExists(atPath: LCToolchainManager.managedFrameworkURL.path)
    }

    var body: some View {
        onDeviceCompilerSection
        toolchainBackendAndRemoteSection
    }

    // MARK: - On-Device Compiler (LCToolchain) Section

    private var onDeviceCompilerSection: some View {
        let info = toolchainManager.inspection
        return Section {
            onDeviceStatusCard(info: info)

            if isToolchainTransferActive {
                toolchainTransferProgressView
            }

            if let errorMsg = toolchainManager.lastError, !errorMsg.isEmpty {
                Label(errorMsg, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let feedback = toolchainFeedbackMessage, !feedback.isEmpty {
                Label(feedback, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            // Check Releases
            Button(action: checkReleases) {
                HStack(spacing: 8) {
                    if toolchainManager.isFetchingReleases {
                        ProgressView().controlSize(.small)
                        Text("Checking GitHub Releases…")
                    } else {
                        Label("Check Releases", systemImage: "arrow.down.circle.fill")
                            .fontWeight(.semibold)
                    }
                }
            }
            .disabled(toolchainManager.isFetchingReleases || isToolchainTransferActive)

            // Fetched GitHub Release Assets (1-tap download)
            if !toolchainManager.availableReleases.isEmpty {
                ForEach(toolchainManager.availableReleases) { asset in
                    releaseAssetRow(asset: asset)
                }
            } else if hasCheckedReleases && !toolchainManager.isFetchingReleases {
                Text("No LCToolchain release assets found in \(LCToolchainManager.defaultReleaseRepo) yet. Use Download from URL or Import Local Archive.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Download from URL Sheet
            Button {
                customDownloadURLInput = ""
                customDownloadSHA256Input = ""
                showDownloadURLSheet = true
            } label: {
                Label("Download from URL…", systemImage: "link.badge.plus")
            }
            .disabled(isToolchainTransferActive)

            // Import Local Archive
            Button { showArchiveImporter = true } label: {
                Label("Import Local .zip / .tar.xz", systemImage: "doc.zipper")
            }
            .disabled(isToolchainTransferActive)

            // Re-Sign with P12 (when downloaded / managed framework exists or needs signing)
            if hasManagedToolchainOnDisk || info.location == .downloaded || info.signatureState == .unsignedOrInvalid {
                VStack(alignment: .leading, spacing: 4) {
                    Button(action: resignToolchain) {
                        HStack(spacing: 8) {
                            if isResigning {
                                ProgressView().controlSize(.small)
                                Text("Re-Signing with P12…")
                            } else {
                                Label(
                                    info.signatureState == .unsignedOrInvalid ? "Re-Sign with P12 (Required)" : "Re-Sign with P12",
                                    systemImage: "signature"
                                )
                                .fontWeight(info.signatureState == .unsignedOrInvalid ? .semibold : .regular)
                            }
                        }
                    }
                    .disabled(isResigning || isToolchainTransferActive || !hasManagedToolchainOnDisk || !toolchainManager.hasP12SigningCertificate())

                    if !toolchainManager.hasP12SigningCertificate() {
                        Text("Import a P12 certificate in LiveContainer Settings to sign downloaded toolchains.")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }

            // Verify Toolchain
            Button(action: verifyToolchain) {
                Label("Verify Toolchain", systemImage: "checkmark.shield")
            }
            .disabled(isToolchainTransferActive || isResigning)

            // Delete Managed Toolchain
            if hasManagedToolchainOnDisk {
                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    Label("Delete Managed Toolchain", systemImage: "trash")
                }
                .disabled(isToolchainTransferActive || isResigning || buildManager.isBuilding)
            }
        } header: {
            Text("On-Device Compiler (LCToolchain)")
        } footer: {
            Text("Downloads or imports LCToolchain.framework into Application Support/Toolchain and signs Mach-O binaries with your P12 certificate for AMFI-safe on-device Swift/Clang/LLD builds.")
        }
        .sheet(isPresented: $showDownloadURLSheet) {
            downloadFromURLSheet
        }
        .fileImporter(
            isPresented: $showArchiveImporter,
            allowedContentTypes: Self.archiveTypes,
            allowsMultipleSelection: false
        ) { result in
            handleArchiveImport(result)
        }
        .confirmationDialog(
            "Delete Managed LCToolchain?",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete Toolchain", role: .destructive) { deleteManagedToolchain() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes Application Support/Toolchain/LCToolchain.framework and unpacked compiler-rt cache. You can re-download it anytime.")
        }
        .alert(
            "On-Device Toolchain",
            isPresented: Binding(
                get: { toolchainAlertMessage != nil },
                set: { if !$0 { toolchainAlertMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(toolchainAlertMessage ?? "")
        }
        .task(id: toolchainFeedbackMessage) {
            guard toolchainFeedbackMessage != nil else { return }
            try? await Task.sleep(for: .seconds(3.0))
            toolchainFeedbackMessage = nil
        }
    }

    @ViewBuilder
    private func onDeviceStatusCard(info: LCToolchainInspection) -> some View {
        let badge = statusBadgeMeta(for: info)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                LCAgentBadgePill(badge.title, systemImage: badge.icon, tint: badge.tint)
                Spacer()
                if info.diskBytes > 0 {
                    Text(info.diskBytes.formatted(.byteCount(style: .file)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Text(info.summary)
                .font(.caption)
                .foregroundStyle(.secondary)

            if info.swiftTag != nil || info.builtWithSDKVersion != nil {
                HStack(spacing: 8) {
                    if let tag = info.swiftTag, !tag.isEmpty {
                        Text("Swift: \(tag)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    if let sdkVer = info.builtWithSDKVersion, !sdkVer.isEmpty {
                        Text("SDK: \(sdkVer)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // Capability badges
            if info.location != .notInstalled {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        LCAgentBadgePill(
                            "Swift",
                            systemImage: info.hasSwiftFrontend ? "checkmark.circle.fill" : "xmark.circle",
                            tint: info.hasSwiftFrontend ? .green : .secondary
                        )
                        LCAgentBadgePill(
                            "Clang",
                            systemImage: info.hasClang ? "checkmark.circle.fill" : "minus.circle",
                            tint: info.hasClang ? .green : .secondary
                        )
                        LCAgentBadgePill(
                            "LLD",
                            systemImage: info.hasLinker ? "checkmark.circle.fill" : "xmark.circle",
                            tint: info.hasLinker ? .green : .secondary
                        )
                    }
                    HStack(spacing: 6) {
                        let macroLabel = info.hasInProcessPluginServer
                            ? "Macros (\(info.macroPluginCount), In-Proc)"
                            : "Macros (\(info.macroPluginCount))"
                        LCAgentBadgePill(
                            macroLabel,
                            systemImage: info.macroPluginCount > 0 || info.hasInProcessPluginServer ? "puzzlepiece.extension.fill" : "puzzlepiece.extension",
                            tint: info.macroPluginCount > 0 || info.hasInProcessPluginServer ? .blue : .secondary
                        )
                        LCAgentBadgePill(
                            "ResourceDir",
                            systemImage: info.hasResourceDir ? "checkmark.circle.fill" : "exclamationmark.circle",
                            tint: info.hasResourceDir ? .green : .orange
                        )
                        LCAgentBadgePill(
                            "RT",
                            systemImage: info.hasCompilerRT ? "checkmark.circle.fill" : "exclamationmark.circle",
                            tint: info.hasCompilerRT ? .green : .orange
                        )
                    }
                }
            }

            if let displayPath = info.frameworkPath ?? info.binaryPath, !displayPath.isEmpty {
                Text(displayPath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if !info.issues.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(info.issues.enumerated()), id: \.offset) { _, issue in
                        Label(issue, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(info.signatureState == .unsignedOrInvalid ? .orange : .secondary)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
    }

    private var toolchainTransferProgressView: some View {
        let clamped = min(max(toolchainManager.downloadProgress, 0), 1)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(toolchainManager.statusMessage.isEmpty ? "Downloading LCToolchain…" : toolchainManager.statusMessage)
                    .font(.caption.weight(.medium))
                    .lineLimit(2)
                Spacer()
                Text("\(Int((clamped * 100).rounded()))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: clamped)
                .tint(.accentColor)
            HStack(spacing: 8) {
                Button {
                    if toolchainManager.isDownloadPaused {
                        toolchainManager.resumeDownload()
                    } else {
                        toolchainManager.pauseDownload()
                    }
                } label: {
                    Label(
                        toolchainManager.isDownloadPaused ? "Resume" : "Pause",
                        systemImage: toolchainManager.isDownloadPaused ? "play.fill" : "pause.fill"
                    )
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(role: .destructive) {
                    toolchainManager.cancelDownload()
                } label: {
                    Label("Cancel", systemImage: "xmark")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }

    private func releaseAssetRow(asset: LCToolchainReleaseAsset) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(asset.releaseName)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(asset.assetName)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(asset.tagName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if asset.sizeBytes > 0 {
                        Text("• \(asset.sizeBytes.formatted(.byteCount(style: .file)))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if asset.sha256URL != nil {
                        LCStatusPill(text: "SHA-256", systemImage: "checkmark.seal", tint: .blue)
                    }
                }
            }
            Spacer()
            Button {
                downloadReleaseAsset(asset)
            } label: {
                Label("Install", systemImage: "arrow.down.circle.fill")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.small)
            .disabled(isToolchainTransferActive)
        }
        .padding(.vertical, 2)
    }

    private var downloadFromURLSheet: some View {
        let trimmedURL = customDownloadURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let validationMsg = trimmedURL.isEmpty ? nil : LCAgentEndpointValidator.validationMessage(for: trimmedURL)

        return NavigationStack {
            Form {
                Section {
                    TextField("https://…/LCToolchain.framework.zip", text: $customDownloadURLInput)
                        .font(.caption.monospaced())
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    if let validationMsg {
                        Label(validationMsg, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    TextField("Expected SHA-256 (Optional)", text: $customDownloadSHA256Input)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Toolchain Archive URL")
                } footer: {
                    Text("Supports .zip, .tar.xz, and .tar.gz archives containing LCToolchain.framework or LCToolchain.xcframework.")
                }

                Section {
                    Button {
                        let urlToDownload = trimmedURL
                        let sha = customDownloadSHA256Input.trimmingCharacters(in: .whitespacesAndNewlines)
                        showDownloadURLSheet = false
                        startURLDownload(urlString: urlToDownload, expectedSHA256: sha.isEmpty ? nil : sha)
                    } label: {
                        Label("Download & Install", systemImage: "arrow.down.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(trimmedURL.isEmpty || validationMsg != nil || isToolchainTransferActive)
                }
            }
            .navigationTitle("Download LCToolchain")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showDownloadURLSheet = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    // MARK: - Toolchain Backend & Remote Mac Builder Section

    private var toolchainBackendAndRemoteSection: some View {
        Section {
            Picker("Toolchain Backend", selection: $settings.preferredBackend) {
                ForEach(LCStudioToolchainBackendKind.allCases) { backend in
                    Label(backend.displayName, systemImage: backend.systemImage).tag(backend)
                }
            }

            if settings.preferredBackend == .onDevice {
                onDevicePrerequisiteNotice
            }

            if settings.preferredBackend == .custom {
                customToolchainControls
            }

            if settings.preferredBackend == .auto || settings.preferredBackend == .remoteBuilder {
                remoteMacControls
            }
        } header: {
            Text("Toolchain Backend & Remote Builder")
        } footer: {
            Text("Auto uses the On-Device Toolchain (LCToolchain) when installed and signed, and falls back to Remote Mac Builder. Auth tokens are stored in Keychain.")
        }
        .confirmationDialog("Clear Remote Builder Token?", isPresented: $showClearTokenConfirm, titleVisibility: .visible) {
            Button("Clear Token", role: .destructive) { clearToken() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the Keychain auth token saved for \(projectName).")
        }
        .onAppear {
            buildManager.refreshToolchainAvailability()
            toolchainManager.refreshInspection(customPath: customToolchainPathForInspection)
            refreshTokenStatus()
        }
        .onChange(of: projectId) { _, _ in
            refreshTokenStatus()
            testResult = nil
            testErrorMessage = nil
        }
        .onChange(of: settings.preferredBackend) { _, _ in
            toolchainManager.refreshInspection(customPath: customToolchainPathForInspection)
            testResult = nil
            testErrorMessage = nil
        }
        .onChange(of: prefs.customToolchainURL) { _, _ in
            testResult = nil
            testErrorMessage = nil
        }
        .task(id: copiedCompanion) {
            guard copiedCompanion else { return }
            try? await Task.sleep(for: .seconds(2.2))
            copiedCompanion = false
        }
    }

    @ViewBuilder
    private var onDevicePrerequisiteNotice: some View {
        let info = toolchainManager.inspection
        let installedSDKs = sdkManager.installedSDKs
        let hasInstalledSDK = !installedSDKs.isEmpty
        let hasSelectedSDK = installedSDKs.contains(where: { $0.version == settings.sdkVersion })
        let missingToolchain = info.location == .notInstalled || info.binaryPath == nil
        let needsSigning = !missingToolchain && info.signatureState == .unsignedOrInvalid
        let missingComponents = !missingToolchain && (!info.hasSwiftFrontend || !info.hasLinker)

        if missingToolchain || needsSigning || missingComponents || !hasInstalledSDK || !hasSelectedSDK {
            VStack(alignment: .leading, spacing: 8) {
                Label("On-Device Prerequisites Missing", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)

                if missingToolchain {
                    Text("• LCToolchain.framework is not installed. Download a release or import a local archive to build on-device.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if needsSigning {
                    Text(
                        toolchainManager.hasP12SigningCertificate()
                            ? "• LCToolchain is installed but must be signed with your P12 certificate before building."
                            : "• LCToolchain needs P12 code signing. Import a P12 certificate in LiveContainer Settings first."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if missingComponents {
                    let missingList = [
                        info.hasSwiftFrontend ? nil : "Swift frontend",
                        info.hasLinker ? nil : "LLD linker"
                    ].compactMap { $0 }.joined(separator: " & ")
                    Text("• Installed LCToolchain is missing required components: \(missingList).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !hasInstalledSDK {
                    Text("• No iOS SDK is installed. Download or import an iOS SDK from the SDKs tab.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !hasSelectedSDK {
                    Text("• Selected iOS \(settings.sdkVersion) SDK is not installed on this device.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    if missingToolchain {
                        Button(action: checkReleases) {
                            Label("Check Releases", systemImage: "arrow.down.circle.fill")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(toolchainManager.isFetchingReleases || isToolchainTransferActive)

                        Button {
                            showArchiveImporter = true
                        } label: {
                            Label("Import", systemImage: "doc.zipper")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isToolchainTransferActive)
                    } else if needsSigning && hasManagedToolchainOnDisk && toolchainManager.hasP12SigningCertificate() {
                        Button(action: resignToolchain) {
                            Label("Re-Sign with P12", systemImage: "signature")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isResigning || isToolchainTransferActive)
                    } else if missingComponents {
                        Button(action: verifyToolchain) {
                            Label("Verify Toolchain", systemImage: "checkmark.shield")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isToolchainTransferActive || isResigning)
                    }

                    if hasInstalledSDK && !hasSelectedSDK, let installed = installedSDKs.first {
                        Button {
                            settings.sdkVersion = installed.version
                            onPersistSettings()
                        } label: {
                            Label("Use iOS \(installed.version) SDK", systemImage: "shippingbox.fill")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private var customToolchainControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Custom Toolchain URL or Path").font(.subheadline)
            TextField("https://builder.example.com or /path/to/LCToolchain.framework", text: customToolchainURLBinding)
                .font(.caption.monospaced())
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }

        if let customURLValidationError {
            Label(customURLValidationError, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        }

        if isCustomLocalPath {
            let exists = FileManager.default.fileExists(atPath: trimmedCustomToolchainInput)
            Label(
                exists
                    ? "Local toolchain path exists on disk."
                    : "Local toolchain path was not found on disk.",
                systemImage: exists ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )
            .font(.caption)
            .foregroundStyle(exists ? Color.green : Color.orange)

            Button(action: verifyToolchain) {
                Label("Verify Local Toolchain", systemImage: "checkmark.shield")
            }
            .disabled(isToolchainTransferActive || isResigning)
        } else {
            remoteAuthAndTokenControls

            Button(action: testConnection) {
                HStack(spacing: 8) {
                    if isTesting {
                        ProgressView().controlSize(.small)
                        Text("Testing Connection…")
                    } else {
                        Label("Test Connection", systemImage: "bolt.horizontal.circle.fill").fontWeight(.semibold)
                    }
                }
            }
            .disabled(isTesting || trimmedCustomToolchainInput.isEmpty || customURLValidationError != nil || projectId == nil)

            testBannerView
        }
    }

    @ViewBuilder
    private var remoteAuthAndTokenControls: some View {
        Picker("Authentication", selection: $settings.remoteBuilderAuthMode) {
            ForEach(LCAgentAuthMode.remoteBuilderCases) { mode in
                Text(mode.displayName).tag(mode)
            }
        }

        if settings.remoteBuilderAuthMode == .customHeader {
            TextField("Header Name (e.g. X-API-Key)", text: $settings.remoteBuilderAuthHeaderName)
                .font(.caption.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }

        if settings.remoteBuilderAuthMode != .none { tokenEditorRows }
    }

    @ViewBuilder
    private var remoteMacControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Remote Mac Builder URL").font(.subheadline)
            TextField("http://my-mac.local:8787", text: $settings.remoteBuilderURL)
                .font(.caption.monospaced())
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }

        if let urlValidationError {
            Label(urlValidationError, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
        }

        remoteAuthAndTokenControls

        Button(action: testConnection) {
            HStack(spacing: 8) {
                if isTesting {
                    ProgressView().controlSize(.small)
                    Text("Testing Connection…")
                } else {
                    Label("Test Connection", systemImage: "bolt.horizontal.circle.fill").fontWeight(.semibold)
                }
            }
        }
        .disabled(isTesting || trimmedRemoteURL.isEmpty || urlValidationError != nil || projectId == nil)

        testBannerView

        Button {
            UIPasteboard.general.string = buildManager.macCompanionServerScript
            copiedCompanion = true
        } label: {
            Label(copiedCompanion ? "Copied Mac Companion Script" : "Copy Mac Companion Script", systemImage: copiedCompanion ? "checkmark.circle.fill" : "doc.on.doc")
        }
    }

    @ViewBuilder
    private var tokenEditorRows: some View {
        if hasStoredToken {
            HStack {
                Text("Saved Token")
                Spacer()
                LCAgentBadgePill(maskedTokenPreview ?? "Keychain", systemImage: "lock.fill", tint: .green)
            }
        }
        HStack(spacing: 6) {
            Group {
                if revealToken {
                    TextField(hasStoredToken ? "Replace token…" : "Auth Token (Optional)", text: $remoteTokenInput)
                } else {
                    SecureField(hasStoredToken ? "Replace token…" : "Auth Token (Optional)", text: $remoteTokenInput)
                }
            }
            .font(.caption.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .onSubmit { saveToken() }

            Button { revealToken.toggle() } label: {
                Image(systemName: revealToken ? "eye.slash" : "eye").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(revealToken ? "Hide Token" : "Show Token")
        }
        if !sanitizedTokenInput.isEmpty {
            Button(action: saveToken) { Label("Save Token to Keychain", systemImage: "key.fill") }
        }
        if hasStoredToken {
            Button(role: .destructive) { showClearTokenConfirm = true } label: { Label("Clear Saved Token", systemImage: "trash") }
        }
    }

    @ViewBuilder
    private var testBannerView: some View {
        if let result = testResult {
            VStack(alignment: .leading, spacing: 5) {
                Label(result.message, systemImage: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(result.ok ? Color.green : Color.red)
                HStack(spacing: 6) {
                    if let xcode = LCAgentDisplayHelpers.nonEmpty(result.xcodeVersion) {
                        LCAgentBadgePill(xcode, systemImage: "hammer.fill", tint: .blue)
                    }
                    LCAgentBadgePill("\(result.latencyMs) ms", systemImage: "speedometer", tint: result.ok ? .green : .secondary)
                }
                if !result.availableSDKs.isEmpty {
                    Text("SDKs: \(result.availableSDKs.joined(separator: ", "))").font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        } else if let testErrorMessage {
            Label(testErrorMessage, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
        }
    }

    // MARK: - On-Device Toolchain Actions

    private func statusBadgeMeta(for info: LCToolchainInspection) -> (title: String, icon: String, tint: Color) {
        switch (info.location, info.signatureState) {
        case (.notInstalled, _):
            return ("Not Installed", "shippingbox", .orange)
        case (.embedded, .embeddedTrusted):
            return ("Embedded", "checkmark.seal.fill", .green)
        case (.downloaded, .signedValid):
            return ("Installed & Signed", "checkmark.circle.fill", .green)
        case (.custom, .signedValid):
            return ("Custom & Signed", "checkmark.circle.fill", .green)
        case (_, .unsignedOrInvalid):
            return ("Needs P12 Signing", "signature", .orange)
        default:
            return ("Installed", "info.circle.fill", .blue)
        }
    }

    private func checkReleases() {
        hasCheckedReleases = true
        toolchainFeedbackMessage = nil
        Task {
            do {
                let releases = try await toolchainManager.fetchAvailableReleases()
                if !releases.isEmpty {
                    toolchainFeedbackMessage = "Found \(releases.count) LCToolchain release asset(s)."
                }
            } catch {
                toolchainAlertMessage = error.localizedDescription
            }
        }
    }

    private func downloadReleaseAsset(_ asset: LCToolchainReleaseAsset) {
        startURLDownload(urlString: asset.downloadURL, expectedSHA256: nil)
    }

    private func startURLDownload(urlString: String, expectedSHA256: String?) {
        toolchainFeedbackMessage = nil
        Task {
            do {
                let result = try await toolchainManager.downloadAndInstallToolchain(
                    from: urlString,
                    expectedSHA256: expectedSHA256
                )
                toolchainFeedbackMessage = result.isReadyForOnDeviceBuild
                    ? "LCToolchain installed and ready for builds."
                    : "LCToolchain installed. Tap Re-Sign with P12 before building."
            } catch is CancellationError {
                toolchainFeedbackMessage = "Toolchain download cancelled."
            } catch {
                toolchainAlertMessage = error.localizedDescription
            }
        }
    }

    private func handleArchiveImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            toolchainFeedbackMessage = nil
            Task {
                do {
                    let info = try await toolchainManager.importLocalToolchainArchive(from: url)
                    toolchainFeedbackMessage = info.isReadyForOnDeviceBuild
                        ? "Imported & signed LCToolchain."
                        : "Imported LCToolchain. Tap Re-Sign with P12 before building."
                } catch is CancellationError {
                    toolchainFeedbackMessage = "Toolchain import cancelled."
                } catch {
                    toolchainAlertMessage = error.localizedDescription
                }
            }
        case .failure(let error):
            toolchainAlertMessage = error.localizedDescription
        }
    }

    private func resignToolchain() {
        isResigning = true
        toolchainFeedbackMessage = nil
        Task {
            defer { isResigning = false }
            do {
                let info = try await toolchainManager.resignManagedToolchain()
                toolchainFeedbackMessage = info.isReadyForOnDeviceBuild
                    ? "Re-signed LCToolchain with P12 successfully."
                    : "Signed, but verification reported issues."
            } catch {
                toolchainAlertMessage = error.localizedDescription
            }
        }
    }

    private func verifyToolchain() {
        let info = toolchainManager.verifyToolchain(customPath: customToolchainPathForInspection)
        toolchainFeedbackMessage = info.isReadyForOnDeviceBuild
            ? "Verified: \(info.summary)"
            : info.summary
    }

    private func deleteManagedToolchain() {
        do {
            try toolchainManager.deleteManagedToolchain()
            toolchainFeedbackMessage = "Deleted managed LCToolchain."
        } catch {
            toolchainAlertMessage = error.localizedDescription
        }
    }

    // MARK: - Remote Builder Actions

    private func refreshTokenStatus() {
        guard let projectId else { hasStoredToken = false; maskedTokenPreview = nil; return }
        hasStoredToken = LCAgentKeychain.hasRemoteBuilderToken(for: projectId)
        maskedTokenPreview = LCAgentKeychain.maskedRemoteBuilderTokenPreview(for: projectId)
    }

    private func saveToken() {
        guard let projectId, !sanitizedTokenInput.isEmpty else { return }
        try? LCAgentKeychain.saveRemoteBuilderToken(sanitizedTokenInput, for: projectId)
        remoteTokenInput = ""
        revealToken = false
        refreshTokenStatus()
        onPersistSettings()
    }

    private func clearToken() {
        guard let projectId else { return }
        LCAgentKeychain.deleteRemoteBuilderToken(for: projectId)
        remoteTokenInput = ""
        revealToken = false
        refreshTokenStatus()
    }

    private func testConnection() {
        guard let projectId else { return }
        onPersistSettings()
        var effectiveSettings = settings
        if settings.preferredBackend == .custom {
            effectiveSettings.remoteBuilderURL = trimmedCustomToolchainInput
        }
        let tokenOverride = sanitizedTokenInput.isEmpty ? nil : sanitizedTokenInput
        isTesting = true
        testResult = nil
        testErrorMessage = nil
        Task {
            defer { isTesting = false }
            do {
                let res = try await buildManager.testRemoteBuilderConnection(settings: effectiveSettings, projectId: projectId, tokenOverride: tokenOverride)
                if res.ok, let tokenOverride {
                    try? LCAgentKeychain.saveRemoteBuilderToken(tokenOverride, for: projectId)
                    remoteTokenInput = ""
                    refreshTokenStatus()
                }
                testResult = res
            } catch {
                testErrorMessage = error.localizedDescription
            }
        }
    }
}
