//
//  LCAgentSettingsView.swift
//  LiveContainerSwiftUI
//
//  Primary settings view coordinating provider configuration, credentials, models, behavior, MCP servers, and web search for LiveContainer Studio's AI Agent.
//

import SwiftUI

struct LCAgentSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    let manager = LCAgentSessionManager.shared

    @State var draftConfig: LCAgentProviderConfig = LCAgentSessionManager.shared.config
    @State var customModelIDDraft = ""
    @State var apiKeyInput = ""
    @State var revealAPIKey = false
    @State var hasStoredKey = false
    @State var maskedKeyPreview: String?
    @State var awsAccessKeyIDInput = ""
    @State var awsSecretAccessKeyInput = ""
    @State var awsSessionTokenInput = ""
    @State var revealAWSSecretKey = false
    @State var revealAWSSessionToken = false
    @State var hasStoredAWSCredentials = false
    @State var maskedAWSAccessKeyPreview: String?
    @State var hasStoredOAuthToken = false
    @State var isTestingConnection = false
    @State var testConnectionTask: Task<Void, Never>? = nil
    @State var testConnectionGeneration: Int = 0
    @State var connectionBanner: ConnectionStatusBanner?
    @State var isAuthenticatingOAuth = false
    @State var oauthTask: Task<Void, Never>? = nil
    @State var oauthGeneration: Int = 0
    @State var oauthAuthenticator = LCAgentOAuthAuthenticator()
    @State private var showModelPicker = false
    @State private var showProfiles = false
    @State private var showClearKeyConfirmation = false
    @State private var showClearAWSKeysConfirmation = false
    @State private var showSignOutOAuthConfirmation = false
    @State var errorAlertMessage: String?
    @State private var hasAppeared = false

    struct ConnectionStatusBanner: Equatable {
        let isSuccess: Bool
        let message: String
        let latencyMs: Int?
        let usedFallback: Bool
    }

    var body: some View {
        NavigationStack {
            Form {
                if manager.isIncognito {
                    Section {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "eye.slash.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.purple)
                                .padding(.top, 2)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Incognito Mode Active")
                                    .font(.subheadline.weight(.semibold))
                                Text("Chat history, tool spillover artifacts, and automatic checkpoints are paused from disk persistence until you exit Incognito Mode.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                Section {
                    HStack {
                        Image(systemName: "person.2.circle")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(draftConfig.displayName).font(.subheadline.weight(.semibold))
                            Text("lc.agent.profiles.subtitle".loc)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("lc.agent.profiles.manage".loc) { showProfiles = true }
                            .buttonStyle(.borderless)
                    }
                }

                LCAgentProviderPickerSection(
                    activeProvider: $draftConfig.activeProvider,
                    wireFormatName: draftConfig.activeWireFormat.displayName
                )

                switch draftConfig.activeProvider {
                case .awsBedrock:
                    LCAgentAWSBedrockSection(
                        awsRegion: $draftConfig.awsRegion,
                        awsAuthMode: $draftConfig.awsAuthMode,
                        apiKeyInput: $apiKeyInput,
                        revealAPIKey: $revealAPIKey,
                        awsAccessKeyIDInput: $awsAccessKeyIDInput,
                        awsSecretAccessKeyInput: $awsSecretAccessKeyInput,
                        awsSessionTokenInput: $awsSessionTokenInput,
                        revealAWSSecretKey: $revealAWSSecretKey,
                        revealAWSSessionToken: $revealAWSSessionToken,
                        hasStoredKey: hasStoredKey,
                        maskedKeyPreview: maskedKeyPreview,
                        hasStoredAWSCredentials: hasStoredAWSCredentials,
                        maskedAWSAccessKeyPreview: maskedAWSAccessKeyPreview,
                        isTestingConnection: isTestingConnection,
                        connectionSuccess: connectionBanner?.isSuccess,
                        connectionMessage: connectionBanner?.message,
                        connectionLatencyMs: connectionBanner?.latencyMs,
                        connectionUsedFallback: connectionBanner?.usedFallback ?? false,
                        onRegionPresetSelected: {
                            connectionBanner = nil
                            manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
                        },
                        onSaveBearerKey: saveAPIKey,
                        onRequestClearBearerKey: { showClearKeyConfirmation = true },
                        onSaveAWSKeys: saveAWSCredentials,
                        onRequestClearAWSKeys: { showClearAWSKeysConfirmation = true },
                        onTestConnection: startTestConnection
                    )

                case .azureOpenAI:
                    LCAgentAzureOpenAISection(
                        azureEndpointURL: $draftConfig.azureEndpointURL,
                        azureAuthMode: $draftConfig.azureAuthMode,
                        azureUseResponsesAPI: $draftConfig.azureUseResponsesAPI,
                        apiKeyInput: $apiKeyInput,
                        revealAPIKey: $revealAPIKey,
                        hasStoredKey: hasStoredKey,
                        maskedKeyPreview: maskedKeyPreview,
                        isTestingConnection: isTestingConnection,
                        connectionSuccess: connectionBanner?.isSuccess,
                        connectionMessage: connectionBanner?.message,
                        connectionLatencyMs: connectionBanner?.latencyMs,
                        connectionUsedFallback: connectionBanner?.usedFallback ?? false,
                        onSaveKey: saveAPIKey,
                        onRequestClearKey: { showClearKeyConfirmation = true },
                        onTestConnection: startTestConnection
                    )

                case .custom:
                    LCAgentCustomEndpointAndAuthSection(
                        customBaseURL: $draftConfig.customBaseURL,
                        customWireFormat: $draftConfig.customWireFormat,
                        customAuthMode: $draftConfig.customAuthMode,
                        customAuthHeaderName: $draftConfig.customAuthHeaderName,
                        oauthConfig: $draftConfig.oauthConfig,
                        apiKeyInput: $apiKeyInput,
                        revealAPIKey: $revealAPIKey,
                        hasStoredKey: hasStoredKey,
                        maskedKeyPreview: maskedKeyPreview,
                        hasStoredOAuthToken: hasStoredOAuthToken,
                        isAuthenticatingOAuth: isAuthenticatingOAuth,
                        isTestingConnection: isTestingConnection,
                        connectionSuccess: connectionBanner?.isSuccess,
                        connectionMessage: connectionBanner?.message,
                        connectionLatencyMs: connectionBanner?.latencyMs,
                        connectionUsedFallback: connectionBanner?.usedFallback ?? false,
                        onSaveKey: saveAPIKey,
                        onRequestClearKey: { showClearKeyConfirmation = true },
                        onStartOAuth: startOAuthLoginTask,
                        onRequestSignOutOAuth: { showSignOutOAuthConfirmation = true },
                        onTestConnection: startTestConnection
                    )

                case .appleFoundationModels:
                    LCAgentAppleOnDeviceSection(
                        isTestingConnection: isTestingConnection,
                        connectionSuccess: connectionBanner?.isSuccess,
                        connectionMessage: connectionBanner?.message,
                        connectionLatencyMs: connectionBanner?.latencyMs,
                        onTestConnection: startTestConnection
                    )

                case .anthropic, .openAI, .gemini, .deepSeek, .openRouter, .xAI, .groq, .mistral:
                    LCAgentStandardCredentialsSection(
                        provider: draftConfig.activeProvider,
                        apiKeyInput: $apiKeyInput,
                        revealAPIKey: $revealAPIKey,
                        hasStoredKey: hasStoredKey,
                        maskedKeyPreview: maskedKeyPreview,
                        isTestingConnection: isTestingConnection,
                        connectionSuccess: connectionBanner?.isSuccess,
                        connectionMessage: connectionBanner?.message,
                        connectionLatencyMs: connectionBanner?.latencyMs,
                        connectionUsedFallback: connectionBanner?.usedFallback ?? false,
                        onSaveKey: saveAPIKey,
                        onRequestClearKey: { showClearKeyConfirmation = true },
                        onTestConnection: startTestConnection
                    )
                }

                if draftConfig.activeProvider == .openAI {
                    LCAgentOpenAIOptionsSection(
                        useResponsesAPI: $draftConfig.openAIUseResponsesAPI,
                        isResponsesOnlyModel: LCAgentProviderConfig.isOpenAIResponsesOnlyModel(displayedActiveModelID),
                        selectedModelID: displayedActiveModelID,
                        organization: $draftConfig.openAIOrganization,
                        project: $draftConfig.openAIProject
                    )
                } else if draftConfig.activeProvider == .anthropic {
                    LCAgentAnthropicOptionsSection(
                        enablePromptCaching: $draftConfig.enableAnthropicPromptCaching
                    )
                }

                if draftConfig.activeProvider != .appleFoundationModels {
                    LCAgentExtraHeadersSection(
                        provider: draftConfig.activeProvider,
                        headers: activeExtraHeadersBinding,
                        onDeleteHeader: {
                            manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
                        }
                    )
                }

                LCAgentModelSelectionSection(
                    activeModelDisplayID: displayedActiveModelID,
                    customModelIDDraft: $customModelIDDraft,
                    defaultModelPlaceholder: draftConfig.activeProvider.defaultModelID,
                    isAppleOnDevice: draftConfig.activeProvider == .appleFoundationModels,
                    isLoadingModels: manager.isLoadingModels,
                    isUsingFallbackModels: manager.isUsingFallbackModels,
                    availableModelCount: resolvedModels.count,
                    onOpenPicker: {
                        flushCustomModelIDToDraft()
                        showModelPicker = true
                    },
                    onRefreshModels: {
                        let config = normalizedDraftConfig()
                        manager.saveConfig(config, refreshCatalogIfChanged: false)
                        Task {
                            await manager.refreshModels(
                                configOverride: config,
                                credentialOverride: liveCredentialOverride(),
                                force: true
                            )
                        }
                    }
                )

                LCAgentFallbackModelSection(
                    primaryProvider: draftConfig.activeProvider,
                    primaryModelID: displayedActiveModelID,
                    fallbackProvider: $draftConfig.fallbackProvider,
                    fallbackModelId: $draftConfig.fallbackModelId,
                    fallbackProviderHasCredentials: fallbackProviderHasCredentials,
                    availableModels: resolvedFallbackModels,
                    onPersist: {
                        manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
                    }
                )

                LCAgentBehaviorSettingsSection(
                    activeProvider: draftConfig.activeProvider,
                    selectedModelID: displayedActiveModelID,
                    isIncognito: manager.isIncognito,
                    enableThinking: $draftConfig.enableThinking,
                    reasoningEffort: $draftConfig.reasoningEffort,
                    autoCheckpoint: $draftConfig.autoCheckpoint,
                    maxTurns: $draftConfig.maxTurns,
                    agentMode: $draftConfig.agentMode
                )

                Section {
                    Toggle("Allow Local Network Inspection", isOn: $draftConfig.allowLocalNetworkInspection)
                } header: {
                    Text("Agent Privacy")
                } footer: {
                    Text("Off by default. When on, the AI agent can inspect host iOS/Wi-Fi/cellular addresses (network_inspect), discover Bonjour devices on your LAN (lan_devices), and reach local/LAN URLs via web_fetch or download_file. Public HTTPS is always allowed; commands run through linux_exec are not gated by this switch.")
                }

                LCAgentMCPServersSection()

                LCAgentWebSearchSection()

                LCAgentBackgroundStatusSection(
                    note: LCAgentDisplayHelpers.nonEmpty(manager.backgroundExecutionNote) ?? ""
                )
            }
            .navigationTitle("Agent Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        commitPendingChangesAndPersist()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .sheet(isPresented: $showModelPicker) {
                LCAgentModelPickerSheet(
                    config: normalizedDraftConfig(),
                    credentialOverride: liveSecretOverrideIfAny(),
                    selectedModelID: displayedActiveModelID,
                    onSelect: { modelID in
                        customModelIDDraft = modelID
                        draftConfig.selectedModelByProvider[draftConfig.profileKey] = modelID
                        manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
                    }
                )
            }
            .sheet(isPresented: $showProfiles) {
                LCAgentProviderProfilesView { config in
                    cancelInFlightConnectionTestsAndOAuth()
                    connectionBanner = nil
                    apiKeyInput = ""
                    draftConfig = config
                    customModelIDDraft = config.selectedModelID
                    refreshKeychainIndicators()
                    manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: true)
                    manager.notifyCredentialsChanged()
                }
            }
            .confirmationDialog(
                clearKeyDialogTitle,
                isPresented: $showClearKeyConfirmation,
                titleVisibility: .visible
            ) {
                Button(
                    clearKeyButtonTitle,
                    role: .destructive
                ) {
                    clearAPIKey()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes the stored credential for \(draftConfig.displayName) from the iOS Keychain.")
            }
            .confirmationDialog(
                "Clear Saved AWS Keys?",
                isPresented: $showClearAWSKeysConfirmation,
                titleVisibility: .visible
            ) {
                Button("Clear AWS Keys", role: .destructive) {
                    clearAWSCredentials()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes the stored AWS Access Key ID, Secret Access Key, and Session Token for AWS Bedrock from the iOS Keychain.")
            }
            .confirmationDialog(
                "Sign Out of OAuth?",
                isPresented: $showSignOutOAuthConfirmation,
                titleVisibility: .visible
            ) {
                Button("Sign Out & Clear OAuth Tokens", role: .destructive) {
                    signOutOAuth()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Removes the OAuth access and refresh tokens for your custom endpoint from Keychain without removing any manually saved API token.")
            }
            .alert("Agent Settings", item: $errorAlertMessage) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .onAppear {
                if !hasAppeared {
                    var loaded = manager.config
                    if !loaded.enableThinking && loaded.reasoningEffort != .off {
                        loaded.reasoningEffort = .off
                    } else if loaded.enableThinking && loaded.reasoningEffort.isDisabled {
                        loaded.enableThinking = false
                    }
                    draftConfig = loaded
                    customModelIDDraft = draftConfig.selectedModelID
                    refreshKeychainIndicators()
                    hasAppeared = true
                }
            }
            .onChange(of: draftConfig.activeProvider) { oldProvider, newProvider in
                guard hasAppeared, oldProvider != newProvider else { return }
                cancelInFlightConnectionTestsAndOAuth()
                // Save whatever custom model ID was being edited for the previous provider
                let previousDraft = customModelIDDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                if previousDraft.isEmpty {
                    draftConfig.selectedModelByProvider.removeValue(forKey: oldProvider.rawValue)
                } else {
                    draftConfig.selectedModelByProvider[oldProvider.rawValue] = previousDraft
                }
                pruneBlankExtraHeaders(for: oldProvider)
                apiKeyInput = ""
                revealAPIKey = false
                awsAccessKeyIDInput = ""
                awsSecretAccessKeyInput = ""
                awsSessionTokenInput = ""
                revealAWSSecretKey = false
                revealAWSSessionToken = false
                connectionBanner = nil
                customModelIDDraft = draftConfig.selectedModelID
                refreshKeychainIndicators()
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: true)
            }
            .onChange(of: customModelIDDraft) { _, newValue in
                guard hasAppeared else { return }
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    draftConfig.selectedModelByProvider.removeValue(forKey: draftConfig.profileKey)
                } else {
                    draftConfig.selectedModelByProvider[draftConfig.profileKey] = trimmed
                }
            }
            .onChange(of: draftConfig.customWireFormat) { _, _ in
                guard hasAppeared else { return }
                cancelInFlightConnectionTestsAndOAuth()
                connectionBanner = nil
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
            }
            .onChange(of: draftConfig.customAuthMode) { _, _ in
                guard hasAppeared else { return }
                cancelInFlightConnectionTestsAndOAuth()
                connectionBanner = nil
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
            }
            .onChange(of: draftConfig.awsAuthMode) { _, _ in
                guard hasAppeared else { return }
                cancelInFlightConnectionTestsAndOAuth()
                connectionBanner = nil
                refreshKeychainIndicators()
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
            }
            .onChange(of: draftConfig.azureAuthMode) { _, _ in
                guard hasAppeared else { return }
                cancelInFlightConnectionTestsAndOAuth()
                connectionBanner = nil
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
            }
            .onChange(of: draftConfig.azureUseResponsesAPI) { _, _ in
                guard hasAppeared else { return }
                connectionBanner = nil
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
            }
            .onChange(of: draftConfig.openAIUseResponsesAPI) { _, _ in
                guard hasAppeared else { return }
                connectionBanner = nil
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
            }
            .onChange(of: draftConfig.enableAnthropicPromptCaching) { _, _ in
                guard hasAppeared else { return }
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
            }
            .onChange(of: draftConfig.enableThinking) { _, isEnabled in
                guard hasAppeared else { return }
                if !isEnabled && draftConfig.reasoningEffort != .off {
                    draftConfig.reasoningEffort = .off
                } else if isEnabled && draftConfig.reasoningEffort.isDisabled {
                    draftConfig.reasoningEffort = .auto
                }
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
            }
            .onChange(of: draftConfig.reasoningEffort) { _, newEffort in
                guard hasAppeared else { return }
                let shouldEnable = !newEffort.isDisabled
                if draftConfig.enableThinking != shouldEnable {
                    draftConfig.enableThinking = shouldEnable
                }
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
            }
            .onChange(of: draftConfig.autoCheckpoint) { _, _ in
                guard hasAppeared else { return }
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
            }
            .onChange(of: draftConfig.allowLocalNetworkInspection) { _, _ in
                guard hasAppeared else { return }
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
            }
            .onChange(of: draftConfig.agentMode) { _, _ in
                guard hasAppeared else { return }
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
            }
            .onChange(of: draftConfig.fallbackProvider) { _, _ in
                guard hasAppeared else { return }
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
            }
            .onChange(of: draftConfig.maxTurns) { _, _ in
                guard hasAppeared else { return }
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
            }
            .onDisappear {
                cancelInFlightConnectionTestsAndOAuth()
                commitPendingChangesAndPersist()
            }
        }
    }
}
