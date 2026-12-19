//
//  LCBuilderToolchainSection.swift
//  LiveContainerSwiftUI
//
//  Toolchain backend configuration section for Builder Settings:
//  Auto / On-Device / Remote Mac / Custom Toolchain URL picker, on-device
//  LCToolchain.framework probe badge, Keychain-backed remote auth token,
//  inline connection test banner, and Mac companion script copy.
//

import SwiftUI
import UIKit

struct LCBuilderToolchainSection: View {
    let projectId: String?
    let projectName: String
    @Binding var settings: LCStudioBuildSettings
    let onPersistSettings: () -> Void

    private let buildManager = LCStudioBuildManager.shared
    private let prefs = LCBuilderGlobalPreferences.shared

    @State private var remoteTokenInput = ""
    @State private var revealToken = false
    @State private var hasStoredToken = false
    @State private var maskedTokenPreview: String?
    @State private var showClearTokenConfirm = false
    @State private var isTesting = false
    @State private var testResult: LCRemoteBuilderTestResult?
    @State private var testErrorMessage: String?
    @State private var copiedCompanion = false

    private var trimmedRemoteURL: String { settings.remoteBuilderURL.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var urlValidationError: String? { trimmedRemoteURL.isEmpty ? nil : LCAgentEndpointValidator.validationMessage(for: trimmedRemoteURL) }
    private var sanitizedTokenInput: String { LCAgentKeychain.sanitizeSecret(remoteTokenInput) }
    private var customToolchainURLBinding: Binding<String> { Binding(get: { prefs.customToolchainURL }, set: { prefs.customToolchainURL = $0 }) }

    var body: some View {
        Section {
            Picker("Toolchain Backend", selection: $settings.preferredBackend) {
                ForEach(LCStudioToolchainBackendKind.allCases) { backend in
                    Label(backend.displayName, systemImage: backend.systemImage).tag(backend)
                }
            }

            onDeviceProbeRow

            if settings.preferredBackend == .custom {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Custom Toolchain URL or Path").font(.subheadline)
                    TextField("https://builder.example.com or /path/to/toolchain", text: customToolchainURLBinding)
                        .font(.caption.monospaced())
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }

            if settings.preferredBackend == .auto || settings.preferredBackend == .remoteBuilder {
                remoteMacControls
            }
        } header: {
            Text("Toolchain")
        } footer: {
            Text("Auto uses the embedded on-device Swift/Clang/LLD toolchain when installed and falls back to Remote Mac Builder. Tokens are stored in Keychain.")
        }
        .confirmationDialog("Clear Remote Builder Token?", isPresented: $showClearTokenConfirm, titleVisibility: .visible) {
            Button("Clear Token", role: .destructive) { clearToken() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the Keychain auth token saved for \(projectName).")
        }
        .onAppear {
            buildManager.refreshToolchainAvailability()
            refreshTokenStatus()
        }
        .onChange(of: projectId) { _, _ in
            refreshTokenStatus()
            testResult = nil
            testErrorMessage = nil
        }
        .task(id: copiedCompanion) {
            guard copiedCompanion else { return }
            try? await Task.sleep(for: .seconds(2.2))
            copiedCompanion = false
        }
    }

    private var onDeviceProbeRow: some View {
        let avail = buildManager.toolchainAvailability
        return VStack(alignment: .leading, spacing: 5) {
            LCAgentBadgePill(
                avail.onDeviceFrameworkPresent ? "LCToolchain Ready" : "No Embedded Toolchain",
                systemImage: avail.onDeviceFrameworkPresent ? "checkmark.circle.fill" : "info.circle.fill",
                tint: avail.onDeviceFrameworkPresent ? .green : .orange
            )
            Text(avail.description).font(.caption).foregroundStyle(.secondary)
            if let path = avail.onDevicePath, !path.isEmpty {
                Text(path).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.vertical, 2)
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
        let tokenOverride = sanitizedTokenInput.isEmpty ? nil : sanitizedTokenInput
        isTesting = true
        testResult = nil
        testErrorMessage = nil
        Task {
            defer { isTesting = false }
            do {
                let res = try await buildManager.testRemoteBuilderConnection(settings: settings, projectId: projectId, tokenOverride: tokenOverride)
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
