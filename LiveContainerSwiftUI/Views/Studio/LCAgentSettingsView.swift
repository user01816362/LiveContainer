//
//  LCAgentSettingsView.swift
//  LiveContainerSwiftUI
//
//  Provider, Keychain API Key, Custom Endpoint, RFC 7636 PKCE OAuth Login,
//  live searchable Model Picker, Reasoning & Auto-Checkpoint controls, and
//  Background Execution status for LiveContainer Studio's AI Agent.
//

import SwiftUI

struct LCAgentSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    private let manager = LCAgentSessionManager.shared

    @State private var draftConfig: LCAgentProviderConfig = LCAgentSessionManager.shared.config
    @State private var apiKeyInput = ""
    @State private var hasStoredKey = false
    @State private var hasStoredOAuthToken = false
    @State private var isTestingConnection = false
    @State private var connectionBanner: ConnectionStatusBanner?
    @State private var isAuthenticatingOAuth = false
    @State private var oauthAuthenticator = LCAgentOAuthAuthenticator()
    @State private var showModelPicker = false
    @State private var errorAlertMessage: String?

    private struct ConnectionStatusBanner: Equatable {
        let isSuccess: Bool
        let message: String
    }

    var body: some View {
        NavigationStack {
            Form {
                LCAgentProviderPickerSection(
                    activeProvider: $draftConfig.activeProvider,
                    wireFormatName: draftConfig.activeWireFormat.displayName
                )

                if draftConfig.activeProvider != .appleFoundationModels {
                    LCAgentCredentialsSection(
                        provider: draftConfig.activeProvider,
                        apiKeyInput: $apiKeyInput,
                        hasStoredKey: hasStoredKey,
                        isTestingConnection: isTestingConnection,
                        connectionSuccess: connectionBanner?.isSuccess,
                        connectionMessage: connectionBanner?.message,
                        onSaveKey: saveAPIKey,
                        onClearKey: clearAPIKey,
                        onTestConnection: {
                            Task { await testConnection() }
                        }
                    )
                } else {
                    LCAgentAppleOnDeviceSection(
                        isTestingConnection: isTestingConnection,
                        connectionSuccess: connectionBanner?.isSuccess,
                        connectionMessage: connectionBanner?.message,
                        onTestConnection: {
                            Task { await testConnection() }
                        }
                    )
                }

                if draftConfig.activeProvider == .custom {
                    LCAgentCustomEndpointSection(
                        customBaseURL: $draftConfig.customBaseURL,
                        customWireFormat: $draftConfig.customWireFormat,
                        oauthConfig: $draftConfig.oauthConfig,
                        hasStoredOAuthToken: hasStoredOAuthToken,
                        isAuthenticatingOAuth: isAuthenticatingOAuth,
                        onStartOAuth: {
                            Task { await startOAuthLogin() }
                        },
                        onSignOutOAuth: signOutOAuth
                    )
                }

                LCAgentModelSelectionSection(
                    selectedModelID: $draftConfig.selectedModelID,
                    isLoadingModels: manager.isLoadingModels,
                    availableModelCount: resolvedModels.count,
                    onOpenPicker: { showModelPicker = true },
                    onRefreshModels: {
                        persistConfig()
                        Task { await manager.refreshModels() }
                    }
                )

                LCAgentBehaviorSettingsSection(
                    enableThinking: $draftConfig.enableThinking,
                    autoCheckpoint: $draftConfig.autoCheckpoint,
                    maxTurns: $draftConfig.maxTurns
                )

                LCAgentBackgroundStatusSection(
                    note: LCAgentDisplayHelpers.nonEmpty(manager.backgroundExecutionNote) ?? ""
                )
            }
            .navigationTitle("Agent Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        persistConfig()
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $showModelPicker) {
                LCAgentModelPickerSheet(
                    provider: draftConfig.activeProvider,
                    models: resolvedModels,
                    selectedModelID: draftConfig.selectedModelID,
                    isLoading: manager.isLoadingModels,
                    onSelect: { modelID in
                        draftConfig.selectedModelID = modelID
                        persistConfig()
                    },
                    onRefresh: {
                        persistConfig()
                        Task { await manager.refreshModels() }
                    }
                )
            }
            .alert("Agent Settings", item: $errorAlertMessage) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .onAppear {
                draftConfig = manager.config
                refreshKeychainIndicators()
            }
            .onChange(of: draftConfig) { oldValue, newValue in
                persistConfig()
                if oldValue.activeProvider != newValue.activeProvider {
                    apiKeyInput = ""
                    connectionBanner = nil
                    refreshKeychainIndicators()
                    Task { await manager.refreshModels() }
                }
            }
            .onDisappear {
                oauthAuthenticator.cancel()
            }
        }
    }

    private var resolvedModels: [LCAgentModelOption] {
        let fetched = manager.availableModels.filter { $0.provider == draftConfig.activeProvider }
        return fetched.isEmpty ? draftConfig.activeProvider.fallbackModels : fetched
    }

    private func persistConfig() {
        manager.saveConfig(draftConfig)
    }

    private func refreshKeychainIndicators() {
        hasStoredKey = LCAgentKeychain.hasAPIKey(for: draftConfig.activeProvider)
        hasStoredOAuthToken = LCAgentKeychain.loadOAuthToken(account: "custom") != nil
    }

    private func saveAPIKey() {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try LCAgentKeychain.saveAPIKey(trimmed, for: draftConfig.activeProvider)
            apiKeyInput = ""
            refreshKeychainIndicators()
            connectionBanner = ConnectionStatusBanner(
                isSuccess: true,
                message: "Saved API key in Keychain for \(draftConfig.activeProvider.displayName)."
            )
            Task { await manager.refreshModels() }
        } catch {
            errorAlertMessage = error.localizedDescription
        }
    }

    private func clearAPIKey() {
        LCAgentKeychain.deleteAPIKey(for: draftConfig.activeProvider)
        apiKeyInput = ""
        refreshKeychainIndicators()
        connectionBanner = nil
    }

    private func testConnection() async {
        persistConfig()
        isTestingConnection = true
        connectionBanner = nil
        defer { isTestingConnection = false }

        do {
            let reply = try await LCAgentLLMClient.testConnection(config: draftConfig)
            let cleaned = reply.trimmingCharacters(in: .whitespacesAndNewlines)
            connectionBanner = ConnectionStatusBanner(
                isSuccess: true,
                message: cleaned.isEmpty ? "Connected to \(draftConfig.activeProvider.displayName)." : cleaned
            )
        } catch {
            connectionBanner = ConnectionStatusBanner(
                isSuccess: false,
                message: error.localizedDescription
            )
        }
    }

    private func startOAuthLogin() async {
        persistConfig()
        isAuthenticatingOAuth = true
        defer { isAuthenticatingOAuth = false }

        do {
            _ = try await oauthAuthenticator.authenticate(config: draftConfig.oauthConfig)
            refreshKeychainIndicators()
            connectionBanner = ConnectionStatusBanner(
                isSuccess: true,
                message: "Signed in via OAuth PKCE. Token stored securely in Keychain."
            )
            await manager.refreshModels()
        } catch LCAgentError.cancelled {
            // User cancelled authentication sheet.
        } catch {
            errorAlertMessage = error.localizedDescription
        }
    }

    private func signOutOAuth() {
        LCAgentKeychain.deleteOAuthToken(account: "custom")
        LCAgentKeychain.deleteOAuthToken(account: "custom.refresh")
        LCAgentKeychain.deleteAPIKey(for: .custom)
        refreshKeychainIndicators()
        connectionBanner = nil
    }
}

// MARK: - Provider Picker Section

private struct LCAgentProviderPickerSection: View {
    @Binding var activeProvider: LCAgentProviderKind
    let wireFormatName: String

    var body: some View {
        Section {
            Picker("Provider", selection: $activeProvider) {
                ForEach(LCAgentProviderKind.allCases) { provider in
                    Label(provider.displayName, systemImage: provider.systemImage)
                        .tag(provider)
                }
            }

            HStack {
                Text("Protocol")
                Spacer()
                Text(wireFormatName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Model Provider")
        } footer: {
            Text("API keys are stored exclusively in the iOS Keychain (AfterFirstUnlockThisDeviceOnly) and never written to plain-text settings.")
        }
    }
}

// MARK: - Credentials & Test Connection Section

private struct LCAgentCredentialsSection: View {
    let provider: LCAgentProviderKind
    @Binding var apiKeyInput: String
    let hasStoredKey: Bool
    let isTestingConnection: Bool
    let connectionSuccess: Bool?
    let connectionMessage: String?
    let onSaveKey: () -> Void
    let onClearKey: () -> Void
    let onTestConnection: () -> Void

    var body: some View {
        Section {
            HStack {
                Text("Keychain Status")
                Spacer()
                if hasStoredKey {
                    LCAgentBadgePill("Key Stored", systemImage: "lock.fill", tint: .green)
                } else {
                    LCAgentBadgePill(
                        provider.requiresAPIKey ? "Not Set" : "Optional",
                        systemImage: "key",
                        tint: provider.requiresAPIKey ? .orange : .secondary
                    )
                }
            }

            SecureField(
                hasStoredKey ? "Enter new key to replace…" : "Paste \(provider.displayName) API key…",
                text: $apiKeyInput
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .accessibilityLabel("\(provider.displayName) API Key")

            HStack(spacing: 12) {
                Button("Save Key", action: onSaveKey)
                    .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if hasStoredKey {
                    Spacer()
                    Button("Clear Key", role: .destructive, action: onClearKey)
                }
            }

            Button(action: onTestConnection) {
                HStack {
                    if isTestingConnection {
                        ProgressView()
                            .controlSize(.small)
                        Text("Testing Connection…")
                    } else {
                        Label("Test Connection", systemImage: "bolt.horizontal.circle")
                    }
                }
            }
            .disabled(isTestingConnection || (provider.requiresAPIKey && !hasStoredKey))

            if let connectionMessage, let connectionSuccess {
                Label(
                    connectionMessage,
                    systemImage: connectionSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(connectionSuccess ? .green : .red)
            }
        } header: {
            Text("Authentication")
        }
    }
}

// MARK: - Apple On-Device Section

private struct LCAgentAppleOnDeviceSection: View {
    let isTestingConnection: Bool
    let connectionSuccess: Bool?
    let connectionMessage: String?
    let onTestConnection: () -> Void

    var body: some View {
        Section {
            Label("Runs locally using Apple Foundation Models with no API key required.", systemImage: "apple.intelligence")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Button(action: onTestConnection) {
                HStack {
                    if isTestingConnection {
                        ProgressView()
                            .controlSize(.small)
                        Text("Checking Availability…")
                    } else {
                        Label("Check On-Device Availability", systemImage: "checkmark.shield")
                    }
                }
            }
            .disabled(isTestingConnection)

            if let connectionMessage, let connectionSuccess {
                Label(
                    connectionMessage,
                    systemImage: connectionSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(connectionSuccess ? .green : .red)
            }
        } header: {
            Text("Apple Intelligence")
        }
    }
}

// MARK: - Custom Endpoint & OAuth PKCE Section

private struct LCAgentCustomEndpointSection: View {
    @Binding var customBaseURL: String
    @Binding var customWireFormat: LCAgentWireFormat
    @Binding var oauthConfig: LCAgentOAuthConfig
    let hasStoredOAuthToken: Bool
    let isAuthenticatingOAuth: Bool
    let onStartOAuth: () -> Void
    let onSignOutOAuth: () -> Void

    private static let customWireFormats: [LCAgentWireFormat] = LCAgentWireFormat.allCases.filter { $0 != .appleOnDevice }

    @State private var showOAuthFields = false

    private var endpointValidationError: String? {
        let trimmed = customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Enter an https:// or local LAN http:// base URL." }
        do {
            _ = try LCAgentEndpointValidator.validate(trimmed)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Base URL")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("http://127.0.0.1:11434/v1", text: $customBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.subheadline.monospaced())
            }

            if let endpointValidationError {
                Label(endpointValidationError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Picker("Wire Format", selection: $customWireFormat) {
                ForEach(Self.customWireFormats) { format in
                    Text(format.displayName).tag(format)
                }
            }
        } header: {
            Text("Custom / Local Endpoint")
        } footer: {
            Text("Remote endpoints require HTTPS. Plain HTTP is allowed for localhost, 127.0.0.1, private LAN IPs, and *.local hosts (Ollama, LM Studio, vLLM, or proxy gateways).")
        }

        Section {
            HStack {
                Text("OAuth Session")
                Spacer()
                if hasStoredOAuthToken {
                    LCAgentBadgePill("Signed In", systemImage: "checkmark.seal.fill", tint: .green)
                } else {
                    LCAgentBadgePill("Not Signed In", systemImage: "person.badge.key", tint: .secondary)
                }
            }

            DisclosureGroup("Configure PKCE OAuth Endpoints", isExpanded: $showOAuthFields) {
                TextField("Authorization URL (https://…/authorize)", text: $oauthConfig.authorizationEndpoint)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.caption.monospaced())

                TextField("Token URL (https://…/token)", text: $oauthConfig.tokenEndpoint)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.caption.monospaced())

                TextField("Client ID", text: $oauthConfig.clientID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.caption.monospaced())

                TextField("Redirect URI", text: $oauthConfig.redirectURI)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.caption.monospaced())

                TextField("Scopes", text: $oauthConfig.scope)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.caption.monospaced())
            }

            Button(action: onStartOAuth) {
                HStack {
                    if isAuthenticatingOAuth {
                        ProgressView()
                            .controlSize(.small)
                        Text("Authenticating…")
                    } else {
                        Label("Sign In with OAuth (PKCE)", systemImage: "person.badge.key.fill")
                    }
                }
            }
            .disabled(
                isAuthenticatingOAuth
                || oauthConfig.authorizationEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || oauthConfig.tokenEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || oauthConfig.clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )

            if hasStoredOAuthToken {
                Button("Sign Out & Clear OAuth Token", role: .destructive, action: onSignOutOAuth)
            }
        } header: {
            Text("OAuth 2.0 PKCE Login")
        } footer: {
            Text("Authenticates via ASWebAuthenticationSession with S256 PKCE and stores the bearer token in Keychain for this custom gateway.")
        }
    }
}

// MARK: - Model Selection Section

private struct LCAgentModelSelectionSection: View {
    @Binding var selectedModelID: String
    let isLoadingModels: Bool
    let availableModelCount: Int
    let onOpenPicker: () -> Void
    let onRefreshModels: () -> Void

    var body: some View {
        Section {
            Button(action: onOpenPicker) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Active Model")
                            .foregroundStyle(.primary)
                        Text(selectedModelID)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    if isLoadingModels {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("\(availableModelCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            HStack {
                Text("Custom ID")
                Spacer()
                TextField("model-id", text: $selectedModelID)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())
            }

            Button(action: onRefreshModels) {
                Label("Refresh Model Catalog", systemImage: "arrow.clockwise")
            }
            .disabled(isLoadingModels)
        } header: {
            Text("Model")
        }
    }
}

// MARK: - Searchable Model Picker Sheet

private struct LCAgentModelPickerSheet: View {
    @Environment(\.dismiss) private var dismiss

    let provider: LCAgentProviderKind
    let models: [LCAgentModelOption]
    let selectedModelID: String
    let isLoading: Bool
    let onSelect: (String) -> Void
    let onRefresh: () -> Void

    @State private var searchText = ""
    @State private var filteredModels: [LCAgentModelOption] = []

    var body: some View {
        NavigationStack {
            List {
                if isLoading && filteredModels.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Fetching models from \(provider.displayName)…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else if filteredModels.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(filteredModels) { model in
                        LCAgentModelPickerRow(
                            displayName: model.displayName,
                            modelID: model.id,
                            contextWindow: model.contextWindow,
                            supportsThinking: model.supportsThinking,
                            supportsVision: model.supportsVision,
                            isSelected: model.id == selectedModelID,
                            onSelect: {
                                onSelect(model.id)
                                dismiss()
                            }
                        )
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("\(provider.displayName) Models")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Filter models by name or ID")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onRefresh) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(isLoading)
                    .accessibilityLabel("Refresh Models")
                }
            }
            .onAppear { rebuildFilteredModels() }
            .onChange(of: searchText) { _, _ in rebuildFilteredModels() }
            .onChange(of: models) { _, _ in rebuildFilteredModels() }
        }
    }

    private func rebuildFilteredModels() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            filteredModels = models
        } else {
            filteredModels = models.filter { model in
                model.displayName.localizedCaseInsensitiveContains(query)
                || model.id.localizedCaseInsensitiveContains(query)
            }
        }
    }
}

private struct LCAgentModelPickerRow: View {
    let displayName: String
    let modelID: String
    let contextWindow: Int
    let supportsThinking: Bool
    let supportsVision: Bool
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)

                    Text(modelID)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 6) {
                        if contextWindow > 0 {
                            LCAgentBadgePill(formatContextWindow(contextWindow), tint: .secondary)
                        }
                        if supportsThinking {
                            LCAgentBadgePill("Thinking", systemImage: "brain", tint: .purple)
                        }
                        if supportsVision {
                            LCAgentBadgePill("Vision", systemImage: "eye", tint: .blue)
                        }
                    }
                }

                Spacer(minLength: 8)

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.tint)
                        .accessibilityLabel("Selected model")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func formatContextWindow(_ tokens: Int) -> String {
        if tokens >= 1_000_000 {
            return String(format: "%.1fM ctx", Double(tokens) / 1_000_000.0)
        }
        if tokens >= 1_000 {
            return "\(tokens / 1_000)k ctx"
        }
        return "\(tokens) ctx"
    }
}

// MARK: - Behavior & Safety Controls Section

private struct LCAgentBehaviorSettingsSection: View {
    @Binding var enableThinking: Bool
    @Binding var autoCheckpoint: Bool
    @Binding var maxTurns: Int

    var body: some View {
        Section {
            Toggle(isOn: $enableThinking) {
                Label("Extended Thinking", systemImage: "brain.head.profile")
            }

            Toggle(isOn: $autoCheckpoint) {
                Label("Auto-Checkpoint Before Edits", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
            }

            Stepper(value: $maxTurns, in: 1...100, step: 5) {
                HStack {
                    Text("Max Turns")
                    Spacer()
                    Text("\(maxTurns)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Agent Loop & Safety")
        } footer: {
            Text("When Auto-Checkpoint is enabled, LiveContainer snapshots the active project using APFS copy-on-write before the agent modifies files.")
        }
    }
}

// MARK: - Background Execution Status Section

private struct LCAgentBackgroundStatusSection: View {
    let note: String

    var body: some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "bolt.badge.clock.fill")
                    .foregroundStyle(.tint)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Background Continuation")
                        .font(.subheadline.weight(.semibold))
                    Text(note.isEmpty ? "Agent turns persist state after every step and request iOS background execution time when you switch apps." : note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        } header: {
            Text("Execution Runtime")
        }
    }
}
