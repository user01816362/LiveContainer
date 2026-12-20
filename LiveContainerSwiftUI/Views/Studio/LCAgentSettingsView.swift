//
//  LCAgentSettingsView.swift
//  LiveContainerSwiftUI
//
//  Provider, Keychain API Key, Custom Endpoint with Optional Auth & RFC 7636 PKCE
//  OAuth Login, live-input connection testing, auto-fetching searchable Model
//  Picker, Reasoning & Auto-Checkpoint controls, and Background Execution status
//  for LiveContainer Studio's AI Agent.
//

import SwiftUI

struct LCAgentSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    private let manager = LCAgentSessionManager.shared

    @State private var draftConfig: LCAgentProviderConfig = LCAgentSessionManager.shared.config
    @State private var customModelIDDraft = ""
    @State private var apiKeyInput = ""
    @State private var revealAPIKey = false
    @State private var hasStoredKey = false
    @State private var maskedKeyPreview: String?
    @State private var awsAccessKeyIDInput = ""
    @State private var awsSecretAccessKeyInput = ""
    @State private var awsSessionTokenInput = ""
    @State private var revealAWSSecretKey = false
    @State private var revealAWSSessionToken = false
    @State private var hasStoredAWSCredentials = false
    @State private var maskedAWSAccessKeyPreview: String?
    @State private var hasStoredOAuthToken = false
    @State private var isTestingConnection = false
    @State private var testConnectionTask: Task<Void, Never>? = nil
    @State private var testConnectionGeneration: Int = 0
    @State private var connectionBanner: ConnectionStatusBanner?
    @State private var isAuthenticatingOAuth = false
    @State private var oauthTask: Task<Void, Never>? = nil
    @State private var oauthGeneration: Int = 0
    @State private var oauthAuthenticator = LCAgentOAuthAuthenticator()
    @State private var showModelPicker = false
    @State private var showClearKeyConfirmation = false
    @State private var showClearAWSKeysConfirmation = false
    @State private var showSignOutOAuthConfirmation = false
    @State private var errorAlertMessage: String?
    @State private var hasAppeared = false

    private struct ConnectionStatusBanner: Equatable {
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
                    maxTurns: $draftConfig.maxTurns
                )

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
                        draftConfig.selectedModelByProvider[draftConfig.activeProvider.rawValue] = modelID
                        manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
                    }
                )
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
                Text("This removes the stored credential for \(draftConfig.activeProvider.displayName) from the iOS Keychain.")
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
                    draftConfig.selectedModelByProvider.removeValue(forKey: draftConfig.activeProvider.rawValue)
                } else {
                    draftConfig.selectedModelByProvider[draftConfig.activeProvider.rawValue] = trimmed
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

    // MARK: - Helpers

    private var displayedActiveModelID: String {
        let trimmed = customModelIDDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? draftConfig.selectedModelID : trimmed
    }

    private var resolvedModels: [LCAgentModelOption] {
        let fetched = manager.availableModels.filter { $0.provider == draftConfig.activeProvider }
        return fetched.isEmpty ? draftConfig.activeProvider.fallbackModels : fetched
    }

    private var resolvedFallbackModels: [LCAgentModelOption] {
        guard let provider = draftConfig.fallbackProvider ?? (draftConfig.activeProvider == .appleFoundationModels ? nil : draftConfig.activeProvider) else {
            return []
        }
        let fetched = manager.availableModels.filter { $0.provider == provider }
        return fetched.isEmpty ? provider.fallbackModels : fetched
    }

    private var fallbackProviderHasCredentials: Bool {
        let targetProvider: LCAgentProviderKind? = draftConfig.fallbackProvider
            ?? (draftConfig.activeProvider == .appleFoundationModels ? nil : draftConfig.activeProvider)
        guard let targetProvider else { return true }
        if targetProvider == draftConfig.activeProvider {
            switch targetProvider {
            case .appleFoundationModels:
                return true
            case .awsBedrock:
                if draftConfig.awsAuthMode == .awsSigV4 {
                    let hasLiveAWS = !LCAgentKeychain.sanitizeSecret(awsAccessKeyIDInput).isEmpty
                        && !LCAgentKeychain.sanitizeSecret(awsSecretAccessKeyInput).isEmpty
                    return hasStoredAWSCredentials || hasLiveAWS
                }
                return hasStoredKey || !LCAgentKeychain.sanitizeSecret(apiKeyInput).isEmpty
            case .azureOpenAI:
                let hasEndpoint = !draftConfig.azureEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                return hasEndpoint && (hasStoredKey || !LCAgentKeychain.sanitizeSecret(apiKeyInput).isEmpty)
            case .custom:
                switch draftConfig.customAuthMode {
                case .none:
                    return true
                case .oauthPKCE:
                    return hasStoredOAuthToken
                case .bearer, .xAPIKey, .customHeader:
                    return !draftConfig.customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || hasStoredKey
                        || !LCAgentKeychain.sanitizeSecret(apiKeyInput).isEmpty
                case .awsSigV4:
                    return hasStoredAWSCredentials
                }
            case .anthropic, .openAI, .gemini, .deepSeek, .openRouter, .xAI, .groq, .mistral:
                return hasStoredKey || !LCAgentKeychain.sanitizeSecret(apiKeyInput).isEmpty
            }
        }
        return manager.hasCredentials(for: targetProvider)
    }

    private var clearKeyDialogTitle: String {
        switch draftConfig.activeProvider {
        case .custom:
            return "Clear Saved Token?"
        case .awsBedrock:
            return "Clear Saved Bedrock API Key?"
        case .azureOpenAI:
            return draftConfig.azureAuthMode == .bearer ? "Clear Saved Entra ID Token?" : "Clear Saved Azure API Key?"
        case .anthropic, .openAI, .gemini, .deepSeek, .openRouter, .xAI, .groq, .mistral, .appleFoundationModels:
            return "Clear Saved API Key?"
        }
    }

    private var clearKeyButtonTitle: String {
        switch draftConfig.activeProvider {
        case .custom:
            return "Clear Token"
        case .azureOpenAI where draftConfig.azureAuthMode == .bearer:
            return "Clear Token"
        case .anthropic, .openAI, .gemini, .deepSeek, .openRouter, .awsBedrock, .azureOpenAI, .xAI, .groq, .mistral, .appleFoundationModels:
            return "Clear API Key"
        }
    }

    private var activeProviderUsesAWSSigV4: Bool {
        draftConfig.activeProvider == .awsBedrock && draftConfig.awsAuthMode == .awsSigV4
    }

    private var activeProviderAcceptsAPIKeyInput: Bool {
        switch draftConfig.activeProvider {
        case .appleFoundationModels:
            return false
        case .awsBedrock:
            return draftConfig.awsAuthMode != .awsSigV4
        case .azureOpenAI:
            return true
        case .custom:
            return draftConfig.customAuthMode == .bearer
                || draftConfig.customAuthMode == .xAPIKey
                || draftConfig.customAuthMode == .customHeader
        case .anthropic, .openAI, .gemini, .deepSeek, .openRouter, .xAI, .groq, .mistral:
            return true
        }
    }

    private var activeExtraHeadersBinding: Binding<[LCAgentExtraHeader]> {
        let key = draftConfig.activeProvider.rawValue
        return Binding(
            get: { draftConfig.extraHeadersByProvider[key] ?? [] },
            set: { newValue in
                if newValue.isEmpty {
                    draftConfig.extraHeadersByProvider.removeValue(forKey: key)
                } else {
                    draftConfig.extraHeadersByProvider[key] = newValue
                }
            }
        )
    }

    private func flushCustomModelIDToDraft() {
        let trimmed = customModelIDDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            draftConfig.selectedModelByProvider.removeValue(forKey: draftConfig.activeProvider.rawValue)
        } else {
            draftConfig.selectedModelByProvider[draftConfig.activeProvider.rawValue] = trimmed
        }
    }

    private func normalizedDraftConfig() -> LCAgentProviderConfig {
        var config = draftConfig
        config.customBaseURL = config.customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        config.customAuthHeaderName = LCAgentKeychain.sanitizeHeaderName(config.customAuthHeaderName)
        config.azureEndpointURL = config.azureEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        config.awsRegion = config.awsRegion.trimmingCharacters(in: .whitespacesAndNewlines)
        config.openAIOrganization = config.openAIOrganization.trimmingCharacters(in: .whitespacesAndNewlines)
        config.openAIProject = config.openAIProject.trimmingCharacters(in: .whitespacesAndNewlines)
        config.fallbackModelId = config.fallbackModelId.trimmingCharacters(in: .whitespacesAndNewlines)

        var cleanedHeadersByProvider: [String: [LCAgentExtraHeader]] = [:]
        for (providerKey, headers) in config.extraHeadersByProvider {
            let validHeaders: [LCAgentExtraHeader] = headers.compactMap { header in
                let trimmedName = header.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let trimmedValue = header.value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedName.isEmpty else { return nil }
                let sanitizedName = LCAgentKeychain.sanitizeHeaderName(trimmedName, fallback: "")
                guard !sanitizedName.isEmpty else { return nil }
                return LCAgentExtraHeader(id: header.id, name: sanitizedName, value: trimmedValue)
            }
            if !validHeaders.isEmpty {
                cleanedHeadersByProvider[providerKey] = validHeaders
            }
        }
        config.extraHeadersByProvider = cleanedHeadersByProvider

        let trimmedModel = customModelIDDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedModel.isEmpty {
            config.selectedModelByProvider.removeValue(forKey: config.activeProvider.rawValue)
        } else {
            config.selectedModelByProvider[config.activeProvider.rawValue] = trimmedModel
        }
        return config
    }

    private func liveCredentialOverride() -> LCAgentCredentialOverride {
        let sanitizedSecret = LCAgentKeychain.sanitizeSecret(apiKeyInput)

        if draftConfig.activeProvider == .awsBedrock {
            let region = draftConfig.normalizedAWSRegion
            if draftConfig.awsAuthMode == .awsSigV4 {
                let accessKey = LCAgentKeychain.sanitizeSecret(awsAccessKeyIDInput)
                let secretKey = LCAgentKeychain.sanitizeSecret(awsSecretAccessKeyInput)
                let sessionToken = LCAgentKeychain.sanitizeSecret(awsSessionTokenInput)
                return LCAgentCredentialOverride(
                    secret: nil,
                    authMode: .awsSigV4,
                    customHeaderName: nil,
                    awsAccessKeyID: accessKey.isEmpty ? nil : accessKey,
                    awsSecretAccessKey: secretKey.isEmpty ? nil : secretKey,
                    awsSessionToken: sessionToken.isEmpty ? nil : sessionToken,
                    awsRegion: region
                )
            } else {
                return LCAgentCredentialOverride(
                    secret: sanitizedSecret.isEmpty ? nil : sanitizedSecret,
                    authMode: draftConfig.awsAuthMode,
                    customHeaderName: nil,
                    awsRegion: region
                )
            }
        }

        let sanitizedHeader: String?
        switch draftConfig.activeProvider {
        case .custom:
            sanitizedHeader = LCAgentKeychain.sanitizeHeaderName(draftConfig.customAuthHeaderName)
        case .azureOpenAI:
            sanitizedHeader = draftConfig.azureAuthMode == .customHeader ? "api-key" : nil
        case .anthropic, .openAI, .gemini, .deepSeek, .openRouter, .awsBedrock, .xAI, .groq, .mistral, .appleFoundationModels:
            sanitizedHeader = nil
        }

        return LCAgentCredentialOverride(
            secret: sanitizedSecret.isEmpty ? nil : sanitizedSecret,
            authMode: draftConfig.effectiveAuthMode,
            customHeaderName: sanitizedHeader
        )
    }

    private func liveSecretOverrideIfAny() -> LCAgentCredentialOverride? {
        if activeProviderUsesAWSSigV4 {
            let accessKey = LCAgentKeychain.sanitizeSecret(awsAccessKeyIDInput)
            let secretKey = LCAgentKeychain.sanitizeSecret(awsSecretAccessKeyInput)
            let sessionToken = LCAgentKeychain.sanitizeSecret(awsSessionTokenInput)
            guard !accessKey.isEmpty || !secretKey.isEmpty || !sessionToken.isEmpty else {
                return nil
            }
            return liveCredentialOverride()
        }
        let sanitizedSecret = LCAgentKeychain.sanitizeSecret(apiKeyInput)
        guard !sanitizedSecret.isEmpty else { return nil }
        return liveCredentialOverride()
    }

    private func refreshKeychainIndicators() {
        let provider = draftConfig.activeProvider
        hasStoredKey = LCAgentKeychain.hasAPIKey(for: provider)
        maskedKeyPreview = LCAgentKeychain.maskedAPIKeyPreview(for: provider)
        hasStoredAWSCredentials = LCAgentKeychain.hasAWSCredentials()
        maskedAWSAccessKeyPreview = LCAgentKeychain.maskedAWSAccessKeyPreview()
        hasStoredOAuthToken = LCAgentKeychain.hasOAuthToken(account: "custom")
    }

    private func commitPendingChangesAndPersist() {
        flushCustomModelIDToDraft()
        if activeProviderUsesAWSSigV4 {
            let accessKey = LCAgentKeychain.sanitizeSecret(awsAccessKeyIDInput)
            let secretKey = LCAgentKeychain.sanitizeSecret(awsSecretAccessKeyInput)
            let sessionToken = LCAgentKeychain.sanitizeSecret(awsSessionTokenInput)
            if !accessKey.isEmpty && !secretKey.isEmpty {
                if (try? LCAgentKeychain.saveAWSCredentials(
                    accessKeyID: accessKey,
                    secretAccessKey: secretKey,
                    sessionToken: sessionToken.isEmpty ? nil : sessionToken
                )) != nil {
                    awsAccessKeyIDInput = ""
                    awsSecretAccessKeyInput = ""
                    awsSessionTokenInput = ""
                    revealAWSSecretKey = false
                    revealAWSSessionToken = false
                    refreshKeychainIndicators()
                    manager.notifyCredentialsChanged()
                }
            }
        } else if activeProviderAcceptsAPIKeyInput {
            let sanitized = LCAgentKeychain.sanitizeSecret(apiKeyInput)
            if !sanitized.isEmpty {
                if (try? LCAgentKeychain.saveAPIKey(sanitized, for: draftConfig.activeProvider)) != nil {
                    apiKeyInput = ""
                    revealAPIKey = false
                    refreshKeychainIndicators()
                    manager.notifyCredentialsChanged()
                }
            }
        }
        manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
    }

    private func saveAWSCredentials() {
        let accessKey = LCAgentKeychain.sanitizeSecret(awsAccessKeyIDInput)
        let secretKey = LCAgentKeychain.sanitizeSecret(awsSecretAccessKeyInput)
        let sessionToken = LCAgentKeychain.sanitizeSecret(awsSessionTokenInput)
        guard !accessKey.isEmpty, !secretKey.isEmpty else { return }
        do {
            try LCAgentKeychain.saveAWSCredentials(
                accessKeyID: accessKey,
                secretAccessKey: secretKey,
                sessionToken: sessionToken.isEmpty ? nil : sessionToken
            )
            awsAccessKeyIDInput = ""
            awsSecretAccessKeyInput = ""
            awsSessionTokenInput = ""
            revealAWSSecretKey = false
            revealAWSSessionToken = false
            refreshKeychainIndicators()
            manager.notifyCredentialsChanged()
            let config = normalizedDraftConfig()
            manager.saveConfig(config, refreshCatalogIfChanged: false)
            connectionBanner = ConnectionStatusBanner(
                isSuccess: true,
                message: "Saved AWS SigV4 credentials in Keychain for AWS Bedrock.",
                latencyMs: nil,
                usedFallback: false
            )
            Task {
                await manager.refreshModels(configOverride: config, force: true)
            }
        } catch {
            errorAlertMessage = error.localizedDescription
        }
    }

    private func clearAWSCredentials() {
        LCAgentKeychain.deleteAWSCredentials()
        awsAccessKeyIDInput = ""
        awsSecretAccessKeyInput = ""
        awsSessionTokenInput = ""
        revealAWSSecretKey = false
        revealAWSSessionToken = false
        refreshKeychainIndicators()
        manager.notifyCredentialsChanged()
        connectionBanner = nil
    }

    private func saveAPIKey() {
        let sanitized = LCAgentKeychain.sanitizeSecret(apiKeyInput)
        guard !sanitized.isEmpty else { return }
        do {
            try LCAgentKeychain.saveAPIKey(sanitized, for: draftConfig.activeProvider)
            apiKeyInput = ""
            revealAPIKey = false
            refreshKeychainIndicators()
            manager.notifyCredentialsChanged()
            let config = normalizedDraftConfig()
            manager.saveConfig(config, refreshCatalogIfChanged: false)
            connectionBanner = ConnectionStatusBanner(
                isSuccess: true,
                message: "Saved credential in Keychain for \(draftConfig.activeProvider.displayName).",
                latencyMs: nil,
                usedFallback: false
            )
            Task {
                await manager.refreshModels(configOverride: config, force: true)
            }
        } catch {
            errorAlertMessage = error.localizedDescription
        }
    }

    private func clearAPIKey() {
        LCAgentKeychain.deleteAPIKey(for: draftConfig.activeProvider)
        apiKeyInput = ""
        revealAPIKey = false
        refreshKeychainIndicators()
        manager.notifyCredentialsChanged()
        connectionBanner = nil
    }

    private func cancelInFlightConnectionTestsAndOAuth() {
        testConnectionTask?.cancel()
        testConnectionTask = nil
        testConnectionGeneration &+= 1
        isTestingConnection = false

        oauthTask?.cancel()
        oauthTask = nil
        oauthGeneration &+= 1
        oauthAuthenticator.cancel()
        isAuthenticatingOAuth = false
    }

    private func pruneBlankExtraHeaders(for provider: LCAgentProviderKind) {
        let key = provider.rawValue
        guard var list = draftConfig.extraHeadersByProvider[key] else { return }
        list.removeAll { header in
            header.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && header.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if list.isEmpty {
            draftConfig.extraHeadersByProvider.removeValue(forKey: key)
        } else {
            draftConfig.extraHeadersByProvider[key] = list
        }
    }

    private func acceptsAPIKeyInput(for config: LCAgentProviderConfig) -> Bool {
        switch config.activeProvider {
        case .appleFoundationModels:
            return false
        case .awsBedrock:
            return config.awsAuthMode != .awsSigV4
        case .azureOpenAI:
            return true
        case .custom:
            return config.customAuthMode == .bearer
                || config.customAuthMode == .xAPIKey
                || config.customAuthMode == .customHeader
        case .anthropic, .openAI, .gemini, .deepSeek, .openRouter, .xAI, .groq, .mistral:
            return true
        }
    }

    private func startTestConnection() {
        testConnectionTask?.cancel()
        testConnectionGeneration &+= 1
        let gen = testConnectionGeneration

        let configToTest = normalizedDraftConfig()
        let override = liveCredentialOverride()
        let testedUsesAWSSigV4 = configToTest.activeProvider == .awsBedrock && configToTest.awsAuthMode == .awsSigV4
        let testedAcceptsAPIKey = acceptsAPIKeyInput(for: configToTest)
        let testedSecret = LCAgentKeychain.sanitizeSecret(apiKeyInput)
        let testedAWSAccessKey = LCAgentKeychain.sanitizeSecret(awsAccessKeyIDInput)
        let testedAWSSecretKey = LCAgentKeychain.sanitizeSecret(awsSecretAccessKeyInput)
        let testedAWSSessionToken = LCAgentKeychain.sanitizeSecret(awsSessionTokenInput)

        isTestingConnection = true
        connectionBanner = nil

        testConnectionTask = Task { @MainActor in
            defer {
                if testConnectionGeneration == gen {
                    isTestingConnection = false
                    testConnectionTask = nil
                }
            }

            do {
                let result = try await LCAgentLLMClient.testConnection(
                    config: configToTest,
                    credentialOverride: override
                )

                guard !Task.isCancelled,
                      testConnectionGeneration == gen,
                      draftConfig.activeProvider == configToTest.activeProvider else {
                    return
                }

                // Auto-save ONLY the captured tested credentials on successful verification
                if testedUsesAWSSigV4 {
                    if !testedAWSAccessKey.isEmpty && !testedAWSSecretKey.isEmpty {
                        if (try? LCAgentKeychain.saveAWSCredentials(
                            accessKeyID: testedAWSAccessKey,
                            secretAccessKey: testedAWSSecretKey,
                            sessionToken: testedAWSSessionToken.isEmpty ? nil : testedAWSSessionToken
                        )) != nil {
                            if LCAgentKeychain.sanitizeSecret(awsAccessKeyIDInput) == testedAWSAccessKey
                                && LCAgentKeychain.sanitizeSecret(awsSecretAccessKeyInput) == testedAWSSecretKey
                                && LCAgentKeychain.sanitizeSecret(awsSessionTokenInput) == testedAWSSessionToken {
                                awsAccessKeyIDInput = ""
                                awsSecretAccessKeyInput = ""
                                awsSessionTokenInput = ""
                                revealAWSSecretKey = false
                                revealAWSSessionToken = false
                            }
                            refreshKeychainIndicators()
                            manager.notifyCredentialsChanged()
                        }
                    }
                } else if testedAcceptsAPIKey {
                    if !testedSecret.isEmpty {
                        if (try? LCAgentKeychain.saveAPIKey(testedSecret, for: configToTest.activeProvider)) != nil {
                            if LCAgentKeychain.sanitizeSecret(apiKeyInput) == testedSecret {
                                apiKeyInput = ""
                                revealAPIKey = false
                            }
                            refreshKeychainIndicators()
                            manager.notifyCredentialsChanged()
                        }
                    }
                }

                // Never overwrite live draftConfig with stale snapshot; persist sanitized current draft.
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)

                if !result.fetchedModels.isEmpty {
                    manager.applyFetchedModels(result.fetchedModels, for: configToTest)
                }

                let cleaned = result.message.trimmingCharacters(in: .whitespacesAndNewlines)
                connectionBanner = ConnectionStatusBanner(
                    isSuccess: true,
                    message: cleaned.isEmpty ? "Connected to \(configToTest.activeProvider.displayName)." : cleaned,
                    latencyMs: result.latencyMs,
                    usedFallback: result.probeUsedFallback
                )
            } catch is CancellationError {
                return
            } catch LCAgentError.cancelled {
                return
            } catch {
                guard !Task.isCancelled,
                      testConnectionGeneration == gen,
                      draftConfig.activeProvider == configToTest.activeProvider else {
                    return
                }
                connectionBanner = ConnectionStatusBanner(
                    isSuccess: false,
                    message: error.localizedDescription,
                    latencyMs: nil,
                    usedFallback: false
                )
            }
        }
    }

    private func startOAuthLoginTask() {
        oauthTask?.cancel()
        oauthAuthenticator.cancel()
        oauthGeneration &+= 1
        let gen = oauthGeneration

        let config = normalizedDraftConfig()
        manager.saveConfig(config, refreshCatalogIfChanged: false)
        isAuthenticatingOAuth = true

        oauthTask = Task { @MainActor in
            defer {
                if oauthGeneration == gen {
                    isAuthenticatingOAuth = false
                    oauthTask = nil
                }
            }

            do {
                _ = try await oauthAuthenticator.authenticate(config: config.oauthConfig)
                guard !Task.isCancelled,
                      oauthGeneration == gen,
                      draftConfig.activeProvider == .custom,
                      draftConfig.customAuthMode == .oauthPKCE else {
                    return
                }
                refreshKeychainIndicators()
                manager.notifyCredentialsChanged()
                connectionBanner = ConnectionStatusBanner(
                    isSuccess: true,
                    message: "Signed in via OAuth PKCE. Token stored securely in Keychain.",
                    latencyMs: nil,
                    usedFallback: false
                )
                await manager.refreshModels(configOverride: normalizedDraftConfig(), force: true)
            } catch is CancellationError {
                return
            } catch LCAgentError.cancelled {
                // User cancelled authentication sheet.
                return
            } catch {
                guard !Task.isCancelled,
                      oauthGeneration == gen,
                      draftConfig.activeProvider == .custom else {
                    return
                }
                errorAlertMessage = error.localizedDescription
            }
        }
    }

    private func signOutOAuth() {
        LCAgentKeychain.deleteOAuthTokens(account: "custom")
        refreshKeychainIndicators()
        manager.notifyCredentialsChanged()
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

            LabeledContent("Protocol") {
                Text(wireFormatName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Model Provider")
        } footer: {
            Text("Credentials are stored exclusively in the iOS Keychain (AfterFirstUnlockThisDeviceOnly) and never written to plain-text settings.")
        }
    }
}

// MARK: - Custom / Local Endpoint & Optional Authentication Section

private struct LCAgentCustomEndpointAndAuthSection: View {
    @Binding var customBaseURL: String
    @Binding var customWireFormat: LCAgentWireFormat
    @Binding var customAuthMode: LCAgentAuthMode
    @Binding var customAuthHeaderName: String
    @Binding var oauthConfig: LCAgentOAuthConfig
    @Binding var apiKeyInput: String
    @Binding var revealAPIKey: Bool

    let hasStoredKey: Bool
    let maskedKeyPreview: String?
    let hasStoredOAuthToken: Bool
    let isAuthenticatingOAuth: Bool
    let isTestingConnection: Bool
    let connectionSuccess: Bool?
    let connectionMessage: String?
    let connectionLatencyMs: Int?
    let connectionUsedFallback: Bool

    let onSaveKey: () -> Void
    let onRequestClearKey: () -> Void
    let onStartOAuth: () -> Void
    let onRequestSignOutOAuth: () -> Void
    let onTestConnection: () -> Void

    private static let customWireFormats: [LCAgentWireFormat] = LCAgentWireFormat.allCases.filter {
        $0 != .appleOnDevice && $0 != .awsBedrockConverse
    }

    private var endpointValidationMessage: String? {
        LCAgentEndpointValidator.validationMessage(for: customBaseURL)
    }

    private var sanitizedInput: String {
        LCAgentKeychain.sanitizeSecret(apiKeyInput)
    }

    var body: some View {
        Section {
            // 1. Base URL + inline validation
            VStack(alignment: .leading, spacing: 4) {
                Text("Base URL")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("http://127.0.0.1:11434/v1", text: $customBaseURL, axis: .vertical)
                    .lineLimit(1...3)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.subheadline.monospaced())
                    .accessibilityLabel("Custom Endpoint Base URL")
            }

            if let endpointValidationMessage {
                Label(endpointValidationMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            // 2. Wire Format
            Picker("Wire Format", selection: $customWireFormat) {
                ForEach(Self.customWireFormats) { format in
                    Text(format.displayName).tag(format)
                }
            }

            // 3. Optional Authentication directly below URL & Wire Format
            Picker("Authentication", selection: $customAuthMode) {
                ForEach(LCAgentAuthMode.customEndpointCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            switch customAuthMode {
            case .none:
                Label(
                    "No authentication header will be sent (ideal for local Ollama, LM Studio, vLLM, or open gateways).",
                    systemImage: "lock.open"
                )
                .font(.caption)
                .foregroundStyle(.secondary)

            case .customHeader:
                VStack(alignment: .leading, spacing: 4) {
                    Text("Header Name")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("X-API-Key", text: $customAuthHeaderName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                        .accessibilityLabel("Custom Authentication Header Name")
                }

                optionalTokenRows(placeholder: hasStoredKey ? "Enter new token to replace…" : "Token (Optional)")

            case .bearer, .xAPIKey:
                optionalTokenRows(placeholder: hasStoredKey ? "Enter new token to replace…" : "API Token (Optional)")

            case .oauthPKCE:
                oauthControls

            case .awsSigV4:
                Label(
                    "Use the dedicated AWS Bedrock provider preset above for AWS SigV4 signing.",
                    systemImage: "info.circle"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            // 4. Test Connection & Fetch Models right inside the Endpoint/Auth section
            Button(action: onTestConnection) {
                HStack(spacing: 8) {
                    if isTestingConnection {
                        ProgressView()
                            .controlSize(.small)
                        Text("Testing Connection & Fetching Models…")
                    } else {
                        Label("Test Connection & Fetch Models", systemImage: "bolt.horizontal.circle.fill")
                            .fontWeight(.semibold)
                    }
                }
                .frame(minHeight: 44)
            }
            .disabled(isTestingConnection || endpointValidationMessage != nil)

            if let connectionMessage, let connectionSuccess {
                LCAgentConnectionStatusBannerView(
                    isSuccess: connectionSuccess,
                    message: connectionMessage,
                    latencyMs: connectionLatencyMs,
                    usedFallback: connectionUsedFallback
                )
            }
        } header: {
            Text("Custom / Local Endpoint")
        } footer: {
            Text("Remote endpoints require HTTPS. Plain HTTP is allowed for localhost, 127.0.0.1, private LAN IPs, and *.local hosts (Ollama, LM Studio, vLLM, or proxy gateways).")
        }
    }

    @ViewBuilder
    private func optionalTokenRows(placeholder: String) -> some View {
        if hasStoredKey {
            LabeledContent("Saved Token") {
                LCAgentBadgePill(
                    maskedKeyPreview ?? "Stored in Keychain",
                    systemImage: "lock.fill",
                    tint: .green
                )
            }
        }

        LCAgentSecretInputRow(
            placeholder: placeholder,
            text: $apiKeyInput,
            isRevealed: $revealAPIKey,
            accessibilityLabel: "Custom Endpoint API Token",
            onSubmit: onSaveKey
        )

        Text("Leave blank if your endpoint does not require a token.")
            .font(.caption)
            .foregroundStyle(.secondary)

        if !sanitizedInput.isEmpty {
            Button("Save Token", action: onSaveKey)
                .fontWeight(.medium)
        }

        if hasStoredKey {
            Button("Clear Token", role: .destructive, action: onRequestClearKey)
        }
    }

    @ViewBuilder
    private var oauthControls: some View {
        LabeledContent("OAuth Session") {
            if hasStoredOAuthToken {
                LCAgentBadgePill("Signed In", systemImage: "checkmark.seal.fill", tint: .green)
            } else {
                LCAgentBadgePill("Not Signed In", systemImage: "person.badge.key", tint: .secondary)
            }
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Authorization URL")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("https://…/authorize", text: $oauthConfig.authorizationEndpoint, axis: .vertical)
                .lineLimit(1...3)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.subheadline.monospaced())
                .accessibilityLabel("OAuth Authorization URL")
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Token URL")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("https://…/token", text: $oauthConfig.tokenEndpoint, axis: .vertical)
                .lineLimit(1...3)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.subheadline.monospaced())
                .accessibilityLabel("OAuth Token URL")
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Client ID")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Client ID", text: $oauthConfig.clientID)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline.monospaced())
                .accessibilityLabel("OAuth Client ID")
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Redirect URI")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("livecontainer://oauth/callback", text: $oauthConfig.redirectURI, axis: .vertical)
                .lineLimit(1...2)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.subheadline.monospaced())
                .accessibilityLabel("OAuth Redirect URI")
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Scope")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("openid profile", text: $oauthConfig.scope)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline.monospaced())
                .accessibilityLabel("OAuth Scope")
        }

        Button(action: onStartOAuth) {
            HStack(spacing: 8) {
                if isAuthenticatingOAuth {
                    ProgressView()
                        .controlSize(.small)
                    Text("Authenticating…")
                } else {
                    Label("Sign In with OAuth (PKCE)", systemImage: "person.badge.key.fill")
                }
            }
            .frame(minHeight: 44)
        }
        .disabled(
            isAuthenticatingOAuth
            || oauthConfig.authorizationEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || oauthConfig.tokenEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || oauthConfig.clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )

        if hasStoredOAuthToken {
            Button("Sign Out of OAuth", role: .destructive, action: onRequestSignOutOAuth)
        }
    }
}

// MARK: - Standard Cloud Provider Authentication Section

private struct LCAgentStandardCredentialsSection: View {
    let provider: LCAgentProviderKind
    @Binding var apiKeyInput: String
    @Binding var revealAPIKey: Bool
    let hasStoredKey: Bool
    let maskedKeyPreview: String?
    let isTestingConnection: Bool
    let connectionSuccess: Bool?
    let connectionMessage: String?
    let connectionLatencyMs: Int?
    let connectionUsedFallback: Bool
    let onSaveKey: () -> Void
    let onRequestClearKey: () -> Void
    let onTestConnection: () -> Void

    private var sanitizedInput: String {
        LCAgentKeychain.sanitizeSecret(apiKeyInput)
    }

    private var headerHint: String {
        switch provider {
        case .anthropic:
            return "Sent via official x-api-key header."
        case .gemini:
            return "Sent via official x-goog-api-key header."
        case .openAI, .deepSeek, .openRouter, .xAI, .groq, .mistral:
            return "Sent via official Authorization: Bearer header."
        case .awsBedrock, .azureOpenAI, .custom, .appleFoundationModels:
            return ""
        }
    }

    var body: some View {
        Section {
            LabeledContent("Keychain Status") {
                if hasStoredKey {
                    LCAgentBadgePill(
                        maskedKeyPreview ?? "Key Stored",
                        systemImage: "lock.fill",
                        tint: .green
                    )
                } else {
                    LCAgentBadgePill("Not Set", systemImage: "key", tint: .orange)
                }
            }

            LCAgentSecretInputRow(
                placeholder: hasStoredKey ? "Enter new key to replace…" : "Paste \(provider.displayName) API key…",
                text: $apiKeyInput,
                isRevealed: $revealAPIKey,
                accessibilityLabel: "\(provider.displayName) API Key",
                onSubmit: onSaveKey
            )

            Button("Save Key", action: onSaveKey)
                .fontWeight(.medium)
                .disabled(sanitizedInput.isEmpty)

            if hasStoredKey {
                Button("Clear Key", role: .destructive, action: onRequestClearKey)
            }

            Button(action: onTestConnection) {
                HStack(spacing: 8) {
                    if isTestingConnection {
                        ProgressView()
                            .controlSize(.small)
                        Text("Testing Connection & Fetching Models…")
                    } else {
                        Label("Test Connection & Fetch Models", systemImage: "bolt.horizontal.circle.fill")
                            .fontWeight(.semibold)
                    }
                }
                .frame(minHeight: 44)
            }
            .disabled(isTestingConnection || (!hasStoredKey && sanitizedInput.isEmpty))

            if let connectionMessage, let connectionSuccess {
                LCAgentConnectionStatusBannerView(
                    isSuccess: connectionSuccess,
                    message: connectionMessage,
                    latencyMs: connectionLatencyMs,
                    usedFallback: connectionUsedFallback
                )
            }
        } header: {
            Text("Authentication")
        } footer: {
            if !headerHint.isEmpty {
                Text(headerHint)
            }
        }
    }
}

// MARK: - AWS Bedrock Endpoint & Auth Section

private struct LCAgentAWSBedrockSection: View {
    @Binding var awsRegion: String
    @Binding var awsAuthMode: LCAgentAuthMode
    @Binding var apiKeyInput: String
    @Binding var revealAPIKey: Bool
    @Binding var awsAccessKeyIDInput: String
    @Binding var awsSecretAccessKeyInput: String
    @Binding var awsSessionTokenInput: String
    @Binding var revealAWSSecretKey: Bool
    @Binding var revealAWSSessionToken: Bool

    let hasStoredKey: Bool
    let maskedKeyPreview: String?
    let hasStoredAWSCredentials: Bool
    let maskedAWSAccessKeyPreview: String?
    let isTestingConnection: Bool
    let connectionSuccess: Bool?
    let connectionMessage: String?
    let connectionLatencyMs: Int?
    let connectionUsedFallback: Bool

    let onRegionPresetSelected: () -> Void
    let onSaveBearerKey: () -> Void
    let onRequestClearBearerKey: () -> Void
    let onSaveAWSKeys: () -> Void
    let onRequestClearAWSKeys: () -> Void
    let onTestConnection: () -> Void

    private static let commonRegions: [(id: String, label: String)] = [
        ("us-east-1", "us-east-1 · N. Virginia"),
        ("us-west-2", "us-west-2 · Oregon"),
        ("us-east-2", "us-east-2 · Ohio"),
        ("eu-west-1", "eu-west-1 · Ireland"),
        ("eu-central-1", "eu-central-1 · Frankfurt"),
        ("ap-northeast-1", "ap-northeast-1 · Tokyo"),
        ("ap-southeast-1", "ap-southeast-1 · Singapore"),
        ("ap-south-1", "ap-south-1 · Mumbai")
    ]

    private var sanitizedAPIKey: String {
        LCAgentKeychain.sanitizeSecret(apiKeyInput)
    }

    private var sanitizedAccessKeyID: String {
        LCAgentKeychain.sanitizeSecret(awsAccessKeyIDInput)
    }

    private var sanitizedSecretAccessKey: String {
        LCAgentKeychain.sanitizeSecret(awsSecretAccessKeyInput)
    }

    private var canSaveAWSKeys: Bool {
        !sanitizedAccessKeyID.isEmpty && !sanitizedSecretAccessKey.isEmpty
    }

    private var canTestConnection: Bool {
        guard !isTestingConnection else { return false }
        if awsAuthMode == .awsSigV4 {
            return hasStoredAWSCredentials || canSaveAWSKeys
        }
        return hasStoredKey || !sanitizedAPIKey.isEmpty
    }

    private var regionPresetBinding: Binding<String> {
        Binding(
            get: {
                let normalized = awsRegion.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if Self.commonRegions.contains(where: { $0.id == normalized }) {
                    return normalized
                }
                return "__custom__"
            },
            set: { newValue in
                if newValue != "__custom__" {
                    awsRegion = newValue
                    onRegionPresetSelected()
                }
            }
        )
    }

    var body: some View {
        Section {
            Picker("AWS Region", selection: regionPresetBinding) {
                ForEach(Self.commonRegions, id: \.id) { region in
                    Text(region.label).tag(region.id)
                }
                Text("Custom Region").tag("__custom__")
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Region ID")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("us-east-1", text: $awsRegion)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())
                    .accessibilityLabel("AWS Region Identifier")
            }

            Picker("Authentication", selection: $awsAuthMode) {
                ForEach(LCAgentAuthMode.awsBedrockCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            switch awsAuthMode {
            case .awsSigV4:
                awsSigV4Rows
            case .bearer, .none, .xAPIKey, .customHeader, .oauthPKCE:
                bedrockBearerKeyRows
            }

            Button(action: onTestConnection) {
                HStack(spacing: 8) {
                    if isTestingConnection {
                        ProgressView()
                            .controlSize(.small)
                        Text("Testing Connection & Fetching Models…")
                    } else {
                        Label("Test Connection & Fetch Models", systemImage: "bolt.horizontal.circle.fill")
                            .fontWeight(.semibold)
                    }
                }
                .frame(minHeight: 44)
            }
            .disabled(!canTestConnection)

            if let connectionMessage, let connectionSuccess {
                LCAgentConnectionStatusBannerView(
                    isSuccess: connectionSuccess,
                    message: connectionMessage,
                    latencyMs: connectionLatencyMs,
                    usedFallback: connectionUsedFallback
                )
            }
        } header: {
            Text("AWS Bedrock")
        } footer: {
            if awsAuthMode == .awsSigV4 {
                Text("Signed on-device with AWS4-HMAC-SHA256 (service: bedrock).")
            } else {
                Text("Uses Amazon Bedrock API Keys (Authorization: Bearer) — no SigV4 required.")
            }
        }
    }

    @ViewBuilder
    private var bedrockBearerKeyRows: some View {
        LabeledContent("Keychain Status") {
            if hasStoredKey {
                LCAgentBadgePill(
                    maskedKeyPreview ?? "Key Stored",
                    systemImage: "lock.fill",
                    tint: .green
                )
            } else {
                LCAgentBadgePill("Not Set", systemImage: "key", tint: .orange)
            }
        }

        LCAgentSecretInputRow(
            placeholder: hasStoredKey ? "Enter new key to replace…" : "Bedrock API Key (ABSK…)",
            text: $apiKeyInput,
            isRevealed: $revealAPIKey,
            accessibilityLabel: "Amazon Bedrock API Key",
            onSubmit: onSaveBearerKey
        )

        Button("Save Key", action: onSaveBearerKey)
            .fontWeight(.medium)
            .disabled(sanitizedAPIKey.isEmpty)

        if hasStoredKey {
            Button("Clear Key", role: .destructive, action: onRequestClearBearerKey)
        }
    }

    @ViewBuilder
    private var awsSigV4Rows: some View {
        LabeledContent("Keychain Status") {
            if hasStoredAWSCredentials {
                LCAgentBadgePill(
                    maskedAWSAccessKeyPreview ?? "AWS Keys Stored",
                    systemImage: "lock.fill",
                    tint: .green
                )
            } else {
                LCAgentBadgePill("Not Set", systemImage: "key", tint: .orange)
            }
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Access Key ID")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(
                hasStoredAWSCredentials ? "Enter new Access Key ID to replace…" : "AKIA… or ASIA…",
                text: $awsAccessKeyIDInput
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.subheadline.monospaced())
            .accessibilityLabel("AWS Access Key ID")
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Secret Access Key")
                .font(.caption)
                .foregroundStyle(.secondary)
            LCAgentSecretInputRow(
                placeholder: hasStoredAWSCredentials ? "Enter new Secret Access Key…" : "AWS Secret Access Key",
                text: $awsSecretAccessKeyInput,
                isRevealed: $revealAWSSecretKey,
                accessibilityLabel: "AWS Secret Access Key",
                onSubmit: onSaveAWSKeys
            )
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Session Token (Optional)")
                .font(.caption)
                .foregroundStyle(.secondary)
            LCAgentSecretInputRow(
                placeholder: "STS Session Token (for ASIA… credentials)",
                text: $awsSessionTokenInput,
                isRevealed: $revealAWSSessionToken,
                accessibilityLabel: "AWS Session Token",
                onSubmit: onSaveAWSKeys
            )
        }

        Button("Save AWS Keys", action: onSaveAWSKeys)
            .fontWeight(.medium)
            .disabled(!canSaveAWSKeys)

        if hasStoredAWSCredentials {
            Button("Clear AWS Keys", role: .destructive, action: onRequestClearAWSKeys)
        }
    }
}

// MARK: - Azure OpenAI Endpoint & Auth Section

private struct LCAgentAzureOpenAISection: View {
    @Binding var azureEndpointURL: String
    @Binding var azureAuthMode: LCAgentAuthMode
    @Binding var azureUseResponsesAPI: Bool
    @Binding var apiKeyInput: String
    @Binding var revealAPIKey: Bool

    let hasStoredKey: Bool
    let maskedKeyPreview: String?
    let isTestingConnection: Bool
    let connectionSuccess: Bool?
    let connectionMessage: String?
    let connectionLatencyMs: Int?
    let connectionUsedFallback: Bool

    let onSaveKey: () -> Void
    let onRequestClearKey: () -> Void
    let onTestConnection: () -> Void

    private var trimmedEndpoint: String {
        azureEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var endpointValidationMessage: String? {
        LCAgentEndpointValidator.validationMessage(for: azureEndpointURL)
    }

    private var sanitizedInput: String {
        LCAgentKeychain.sanitizeSecret(apiKeyInput)
    }

    private var canTestConnection: Bool {
        !isTestingConnection
            && !trimmedEndpoint.isEmpty
            && endpointValidationMessage == nil
            && (hasStoredKey || !sanitizedInput.isEmpty)
    }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Endpoint URL")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(
                    "https://my-resource.openai.azure.com/openai/v1",
                    text: $azureEndpointURL,
                    axis: .vertical
                )
                .lineLimit(1...3)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.subheadline.monospaced())
                .accessibilityLabel("Azure OpenAI Endpoint URL")
            }

            if let endpointValidationMessage {
                Label(endpointValidationMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Picker("Authentication", selection: $azureAuthMode) {
                ForEach(LCAgentAuthMode.azureOpenAICases) { mode in
                    Text(authLabel(for: mode)).tag(mode)
                }
            }

            LabeledContent("Keychain Status") {
                if hasStoredKey {
                    LCAgentBadgePill(
                        maskedKeyPreview ?? "Key Stored",
                        systemImage: "lock.fill",
                        tint: .green
                    )
                } else {
                    LCAgentBadgePill("Not Set", systemImage: "key", tint: .orange)
                }
            }

            LCAgentSecretInputRow(
                placeholder: hasStoredKey
                    ? "Enter new credential to replace…"
                    : (azureAuthMode == .bearer ? "Paste Microsoft Entra ID Bearer token…" : "Paste Azure OpenAI api-key…"),
                text: $apiKeyInput,
                isRevealed: $revealAPIKey,
                accessibilityLabel: azureAuthMode == .bearer ? "Azure Entra ID Bearer Token" : "Azure OpenAI API Key",
                onSubmit: onSaveKey
            )

            Button("Save Key", action: onSaveKey)
                .fontWeight(.medium)
                .disabled(sanitizedInput.isEmpty)

            if hasStoredKey {
                Button("Clear Key", role: .destructive, action: onRequestClearKey)
            }

            Toggle("Use Responses API", isOn: $azureUseResponsesAPI)

            Button(action: onTestConnection) {
                HStack(spacing: 8) {
                    if isTestingConnection {
                        ProgressView()
                            .controlSize(.small)
                        Text("Testing Connection & Fetching Models…")
                    } else {
                        Label("Test Connection & Fetch Models", systemImage: "bolt.horizontal.circle.fill")
                            .fontWeight(.semibold)
                    }
                }
                .frame(minHeight: 44)
            }
            .disabled(!canTestConnection)

            if let connectionMessage, let connectionSuccess {
                LCAgentConnectionStatusBannerView(
                    isSuccess: connectionSuccess,
                    message: connectionMessage,
                    latencyMs: connectionLatencyMs,
                    usedFallback: connectionUsedFallback
                )
            }
        } header: {
            Text("Azure OpenAI")
        } footer: {
            Text("Supports /openai/v1 (recommended) and legacy /openai/deployments/{name}/chat/completions?api-version=… URLs.")
        }
    }

    private func authLabel(for mode: LCAgentAuthMode) -> String {
        switch mode {
        case .customHeader:
            return "api-key Header (Default)"
        case .bearer:
            return "Bearer Token (Entra ID)"
        case .none, .xAPIKey, .oauthPKCE, .awsSigV4:
            return mode.displayName
        }
    }
}

// MARK: - OpenAI Options Section

private struct LCAgentOpenAIOptionsSection: View {
    @Binding var useResponsesAPI: Bool
    let isResponsesOnlyModel: Bool
    let selectedModelID: String
    @Binding var organization: String
    @Binding var project: String

    @State private var showOrgProject = false

    private var hasOrgOrProject: Bool {
        !organization.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var effectiveUseResponsesBinding: Binding<Bool> {
        Binding(
            get: { isResponsesOnlyModel ? true : useResponsesAPI },
            set: { newValue in
                guard !isResponsesOnlyModel else { return }
                useResponsesAPI = newValue
            }
        )
    }

    var body: some View {
        Section {
            Toggle("Use Responses API (/v1/responses)", isOn: effectiveUseResponsesBinding)
                .disabled(isResponsesOnlyModel)

            if isResponsesOnlyModel {
                Label(
                    "Locked ON for \(selectedModelID) — this model only supports the OpenAI Responses API (/v1/responses).",
                    systemImage: "lock.fill"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            DisclosureGroup(isExpanded: $showOrgProject) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("OpenAI-Organization")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("org-… (Optional)", text: $organization)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                        .accessibilityLabel("OpenAI Organization ID")
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("OpenAI-Project")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("proj_… (Optional)", text: $project)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                        .accessibilityLabel("OpenAI Project ID")
                }
            } label: {
                HStack {
                    Text("Organization & Project IDs")
                    Spacer()
                    if hasOrgOrProject {
                        LCAgentBadgePill("Configured", tint: .secondary)
                    }
                }
            }
        } header: {
            Text("OpenAI Options")
        } footer: {
            Text("Automatically used for o3-pro, gpt-5-pro, and Codex models.")
        }
    }
}

// MARK: - Anthropic Options Section

private struct LCAgentAnthropicOptionsSection: View {
    @Binding var enablePromptCaching: Bool

    var body: some View {
        Section {
            Toggle("Prompt Caching", isOn: $enablePromptCaching)
        } header: {
            Text("Anthropic Options")
        } footer: {
            Text("Caches system prompt, tools, and history (up to 90% input savings).")
        }
    }
}

// MARK: - Collapsible Extra HTTP Headers Section

private struct LCAgentExtraHeadersSection: View {
    let provider: LCAgentProviderKind
    @Binding var headers: [LCAgentExtraHeader]
    let onDeleteHeader: () -> Void

    private enum HeaderFieldFocus: Hashable {
        case name(UUID)
        case value(UUID)
    }

    @State private var isExpanded = false
    @FocusState private var focusedField: HeaderFieldFocus?

    private var normalizedNameCounts: [String: Int] {
        var counts: [String: Int] = [:]
        for header in headers {
            let sanitized = LCAgentKeychain.sanitizeHeaderName(header.name, fallback: "")
            guard !sanitized.isEmpty else { continue }
            counts[sanitized.lowercased(), default: 0] += 1
        }
        return counts
    }

    private var validConfiguredCount: Int {
        headers.filter { header in
            let sanitized = LCAgentKeychain.sanitizeHeaderName(header.name, fallback: "")
            let value = header.value.trimmingCharacters(in: .whitespacesAndNewlines)
            return !sanitized.isEmpty && !value.isEmpty
        }.count
    }

    private var disclosureTitle: String {
        validConfiguredCount > 0 ? "Extra HTTP Headers (\(validConfiguredCount))" : "Extra HTTP Headers"
    }

    private func warningMessage(for header: LCAgentExtraHeader, counts: [String: Int]) -> String? {
        let trimmedName = header.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }
        let sanitized = LCAgentKeychain.sanitizeHeaderName(trimmedName, fallback: "")
        if sanitized.isEmpty {
            return "Invalid or restricted HTTP header name."
        }
        if (counts[sanitized.lowercased()] ?? 0) > 1 {
            return "Duplicate header name (case-insensitive)."
        }
        return nil
    }

    private func nameBinding(for id: UUID) -> Binding<String> {
        Binding(
            get: {
                headers.first(where: { $0.id == id })?.name ?? ""
            },
            set: { newValue in
                guard let index = headers.firstIndex(where: { $0.id == id }) else { return }
                headers[index].name = newValue
            }
        )
    }

    private func valueBinding(for id: UUID) -> Binding<String> {
        Binding(
            get: {
                headers.first(where: { $0.id == id })?.value ?? ""
            },
            set: { newValue in
                guard let index = headers.firstIndex(where: { $0.id == id }) else { return }
                headers[index].value = newValue
            }
        )
    }

    var body: some View {
        let nameCounts = normalizedNameCounts

        Section {
            DisclosureGroup(isExpanded: $isExpanded) {
                ForEach(headers) { header in
                    let targetID = header.id
                    let trimmedName = header.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let warning = warningMessage(for: header, counts: nameCounts)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 6) {
                                TextField("Header Name", text: nameBinding(for: targetID))
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.caption.monospaced())
                                    .focused($focusedField, equals: .name(targetID))
                                    .accessibilityLabel("Extra HTTP Header Name")

                                Divider()

                                TextField("Header Value", text: valueBinding(for: targetID))
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.caption.monospaced())
                                    .focused($focusedField, equals: .value(targetID))
                                    .accessibilityLabel("Extra HTTP Header Value")
                            }

                            Button(role: .destructive) {
                                focusedField = nil
                                headers.removeAll { $0.id == targetID }
                                onDeleteHeader()
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(.red)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(trimmedName.isEmpty ? "Remove empty header" : "Remove header \(trimmedName)")
                        }

                        if let warning {
                            Label(warning, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                    .padding(.vertical, 2)
                }

                Button {
                    headers.append(LCAgentExtraHeader())
                } label: {
                    Label("Add Header", systemImage: "plus.circle.fill")
                        .frame(minHeight: 44)
                }

                Text("e.g. cf-aig-authorization for Cloudflare AI Gateway or custom proxy headers.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } label: {
                Label(disclosureTitle, systemImage: "list.bullet.rectangle.portrait")
            }
        }
        .onChange(of: provider) { _, _ in
            focusedField = nil
            isExpanded = false
        }
    }
}

// MARK: - Shared Secret Input Row & Connection Banner

private struct LCAgentSecretInputRow: View {
    let placeholder: String
    @Binding var text: String
    @Binding var isRevealed: Bool
    let accessibilityLabel: String
    let onSubmit: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if isRevealed {
                    TextField(placeholder, text: $text)
                } else {
                    SecureField(placeholder, text: $text)
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.subheadline.monospaced())
            .submitLabel(.done)
            .onSubmit(onSubmit)
            .accessibilityLabel(accessibilityLabel)

            Button {
                isRevealed.toggle()
            } label: {
                Image(systemName: isRevealed ? "eye.slash" : "eye")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isRevealed ? "Hide credential" : "Show credential")
        }
    }
}

private struct LCAgentConnectionStatusBannerView: View {
    let isSuccess: Bool
    let message: String
    let latencyMs: Int?
    let usedFallback: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isSuccess ? Color.green : Color.red)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(message)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(isSuccess ? Color.primary : Color.red)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        if let latencyMs {
                            LCAgentBadgePill("\(latencyMs) ms", systemImage: "speedometer", tint: isSuccess ? .green : .secondary)
                        }
                        if usedFallback && isSuccess {
                            LCAgentBadgePill("Probe Fallback", tint: .orange)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 4)
        .textSelection(.enabled)
    }
}

// MARK: - Apple On-Device Section

private struct LCAgentAppleOnDeviceSection: View {
    let isTestingConnection: Bool
    let connectionSuccess: Bool?
    let connectionMessage: String?
    let connectionLatencyMs: Int?
    let onTestConnection: () -> Void

    var body: some View {
        Section {
            Label("Runs locally using Apple Foundation Models with no API key required.", systemImage: "apple.intelligence")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Label(
                "Tool-calling (file edits, builds, terminal, and MCP tools) requires a cloud provider. Apple Foundation Models runs in chat-only mode.",
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(.caption)
            .foregroundStyle(.orange)

            Button(action: onTestConnection) {
                HStack(spacing: 8) {
                    if isTestingConnection {
                        ProgressView()
                            .controlSize(.small)
                        Text("Checking Availability…")
                    } else {
                        Label("Check On-Device Availability", systemImage: "checkmark.shield")
                    }
                }
                .frame(minHeight: 44)
            }
            .disabled(isTestingConnection)

            if let connectionMessage, let connectionSuccess {
                LCAgentConnectionStatusBannerView(
                    isSuccess: connectionSuccess,
                    message: connectionMessage,
                    latencyMs: connectionLatencyMs,
                    usedFallback: false
                )
            }
        } header: {
            Text("Apple Intelligence")
        }
    }
}

// MARK: - Model Selection Section

private struct LCAgentModelSelectionSection: View {
    let activeModelDisplayID: String
    @Binding var customModelIDDraft: String
    let defaultModelPlaceholder: String
    let isAppleOnDevice: Bool
    let isLoadingModels: Bool
    let isUsingFallbackModels: Bool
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
                        Text(activeModelDisplayID)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    if isLoadingModels {
                        ProgressView()
                            .controlSize(.small)
                    } else if isAppleOnDevice {
                        LCAgentBadgePill("System Managed", tint: .secondary)
                    } else {
                        if isUsingFallbackModels {
                            LCAgentBadgePill("Defaults (\(availableModelCount))", tint: .orange)
                        } else {
                            Text("\(availableModelCount)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isAppleOnDevice)

            VStack(alignment: .leading, spacing: 4) {
                Text("Custom ID")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(defaultModelPlaceholder, text: $customModelIDDraft, axis: .vertical)
                    .lineLimit(1...3)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())
                    .disabled(isAppleOnDevice)
                    .accessibilityLabel("Custom Model ID")

                if isAppleOnDevice {
                    Text("Custom model IDs are unavailable for Apple Foundation Models; the system-managed on-device model is always used.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Button(action: onRefreshModels) {
                Label("Refresh Model Catalog", systemImage: "arrow.clockwise")
            }
            .disabled(isLoadingModels || isAppleOnDevice)
        } header: {
            Text("Model")
        } footer: {
            Text(
                isAppleOnDevice
                    ? "Apple Foundation Models uses the on-device system model provided by iOS."
                    : "Leave Custom ID blank to fall back to the provider's default model, or browse live models above."
            )
        }
    }
}

// MARK: - Fallback Model Section

private struct LCAgentFallbackModelSection: View {
    let primaryProvider: LCAgentProviderKind
    let primaryModelID: String
    @Binding var fallbackProvider: LCAgentProviderKind?
    @Binding var fallbackModelId: String
    let fallbackProviderHasCredentials: Bool
    let availableModels: [LCAgentModelOption]
    let onPersist: () -> Void

    private var trimmedModelID: String {
        fallbackModelId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isApplePrimary: Bool {
        primaryProvider == .appleFoundationModels
    }

    private var effectiveFallbackProvider: LCAgentProviderKind? {
        if let explicit = fallbackProvider {
            return explicit
        }
        return isApplePrimary ? nil : primaryProvider
    }

    private var isRedundantFallback: Bool {
        guard !trimmedModelID.isEmpty, let targetProvider = effectiveFallbackProvider else {
            return false
        }
        let trimmedPrimary = primaryModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        return targetProvider == primaryProvider
            && trimmedModelID.caseInsensitiveCompare(trimmedPrimary) == .orderedSame
    }

    private var isMissingFallbackCredentials: Bool {
        guard let targetProvider = effectiveFallbackProvider else { return false }
        guard !trimmedModelID.isEmpty || fallbackProvider != nil else { return false }
        return !fallbackProviderHasCredentials
    }

    var body: some View {
        Section {
            Picker("Provider", selection: $fallbackProvider) {
                if isApplePrimary {
                    Text("None (Select a cloud provider)")
                        .tag(Optional<LCAgentProviderKind>.none)
                } else {
                    Text("Same as primary")
                        .tag(Optional<LCAgentProviderKind>.none)
                }
                ForEach(LCAgentProviderKind.allCases.filter { $0 != .appleFoundationModels }) { provider in
                    Label(provider.displayName, systemImage: provider.systemImage)
                        .tag(Optional(provider))
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Model ID")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    TextField(
                        isApplePrimary && fallbackProvider == nil ? "Select a cloud provider above" : "Model ID (optional)",
                        text: $fallbackModelId
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())
                    .disabled(isApplePrimary && fallbackProvider == nil)
                    .accessibilityLabel("Fallback Model ID")

                    if !availableModels.isEmpty {
                        Menu("Pick") {
                            ForEach(availableModels) { model in
                                Button {
                                    fallbackModelId = model.id
                                    onPersist()
                                } label: {
                                    if model.id == trimmedModelID {
                                        Label(model.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(model.displayName)
                                    }
                                }
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .buttonStyle(.borderless)
                        .frame(minHeight: 36)
                        .disabled(isApplePrimary && fallbackProvider == nil)
                    }

                    if !trimmedModelID.isEmpty {
                        Button("Clear") {
                            fallbackModelId = ""
                            onPersist()
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .buttonStyle(.borderless)
                        .frame(minHeight: 36)
                    }
                }
            }

            if isApplePrimary && fallbackProvider == nil {
                Text("Apple Foundation Models cannot be used as a fallback provider. Choose a cloud provider above to enable automatic failover.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if isRedundantFallback {
                Label(
                    "Fallback matches the primary provider and model (\(primaryProvider.displayName) · \(trimmedModelID)), so automatic failover will not trigger.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }

            if isMissingFallbackCredentials, let targetProvider = effectiveFallbackProvider {
                Label(
                    "Missing API credentials for \(targetProvider.displayName). Configure credentials for \(targetProvider.displayName) before failover can succeed.",
                    systemImage: "key.slash.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }
        } header: {
            Text("Fallback Model")
        } footer: {
            Text("Optional backup model used automatically if the primary model hits a rate limit or fails before replying.")
        }
    }
}

// MARK: - Smart Auto-Fetching Searchable Model Picker Sheet

private struct LCAgentModelPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let manager = LCAgentSessionManager.shared

    let config: LCAgentProviderConfig
    let credentialOverride: LCAgentCredentialOverride?
    let selectedModelID: String
    let onSelect: (String) -> Void

    @State private var searchText = ""
    @State private var modalityFilter: LCAgentModelModalityFilter = .all

    private var providerModels: [LCAgentModelOption] {
        let fetched = manager.availableModels.filter { $0.provider == config.activeProvider }
        return fetched.isEmpty ? config.activeProvider.fallbackModels : fetched
    }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredModels: [LCAgentModelOption] {
        providerModels.filter { model in
            guard modalityFilter.matches(model) else { return false }
            guard !trimmedSearch.isEmpty else { return true }
            return model.displayName.localizedCaseInsensitiveContains(trimmedSearch)
                || model.id.localizedCaseInsensitiveContains(trimmedSearch)
        }
    }

    private var hasExactModelMatch: Bool {
        guard !trimmedSearch.isEmpty else { return true }
        return providerModels.contains { $0.id.caseInsensitiveCompare(trimmedSearch) == .orderedSame }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                LCAgentModelModalityFilterBar(
                    selectedFilter: $modalityFilter,
                    models: providerModels
                )

                Divider()

                List {
                // Status header
                Section {
                    if manager.isLoadingModels {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Fetching models from \(config.activeProvider.displayName)…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else if manager.isUsingFallbackModels {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .center, spacing: 10) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Built-in Default Models")
                                        .font(.caption.weight(.semibold))
                                    Text(manager.modelFetchError ?? "Live model catalog could not be fetched.")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 6)
                                Button("Retry") {
                                    Task {
                                        await manager.refreshModels(
                                            configOverride: config,
                                            credentialOverride: credentialOverride,
                                            force: true
                                        )
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }

                            VStack(alignment: .leading, spacing: 8) {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Built-in Default Models")
                                            .font(.caption.weight(.semibold))
                                        Text(manager.modelFetchError ?? "Live model catalog could not be fetched.")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Button("Retry") {
                                    Task {
                                        await manager.refreshModels(
                                            configOverride: config,
                                            credentialOverride: credentialOverride,
                                            force: true
                                        )
                                    }
                                }
                                .buttonStyle(.bordered)
                                .buttonSizing(.flexible)
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .accessibilityHidden(true)
                            Text("^[\(providerModels.count) live model](inflect: true)")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            if let fetchedAt = manager.lastModelsFetchedAt {
                                Text(LCAgentDisplayHelpers.formatTimeOnly(fetchedAt))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                // Custom model ID action row when search query has no exact match
                if !trimmedSearch.isEmpty && !hasExactModelMatch {
                    Section {
                        Button {
                            onSelect(trimmedSearch)
                            dismiss()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(.tint)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Use \"\(trimmedSearch)\" as custom model ID")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text("Select this exact model identifier for \(config.activeProvider.displayName)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section {
                    if filteredModels.isEmpty && !manager.isLoadingModels {
                        if modalityFilter != .all && trimmedSearch.isEmpty {
                            ContentUnavailableView {
                                Label("No \(modalityFilter.title) Models", systemImage: modalityFilter.systemImage ?? "sparkles")
                            } description: {
                                Text("No models from \(config.activeProvider.displayName) match the \(modalityFilter.title) filter.")
                            } actions: {
                                Button("Show All Models") {
                                    modalityFilter = .all
                                }
                                .buttonStyle(.bordered)
                            }
                            .listRowBackground(Color.clear)
                        } else {
                            ContentUnavailableView.search(text: searchText)
                                .listRowBackground(Color.clear)
                        }
                    } else {
                        ForEach(filteredModels) { model in
                            LCAgentModelPickerRow(
                                model: model,
                                isSelected: model.id == selectedModelID,
                                onSelect: {
                                    onSelect(model.id)
                                    dismiss()
                                }
                            )
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            }
            .navigationTitle("\(config.activeProvider.displayName) Models")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Filter or enter custom model ID")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task {
                            await manager.refreshModels(
                                configOverride: config,
                                credentialOverride: credentialOverride,
                                force: true
                            )
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(manager.isLoadingModels)
                    .accessibilityLabel("Refresh Models")
                }
            }
            .task(id: config.modelCatalogCacheKey) {
                await manager.refreshModels(
                    configOverride: config,
                    credentialOverride: credentialOverride,
                    force: false
                )
            }
        }
    }
}

// MARK: - Behavior & Safety Controls Section

private struct LCAgentBehaviorSettingsSection: View {
    let activeProvider: LCAgentProviderKind
    let selectedModelID: String
    let isIncognito: Bool
    @Binding var enableThinking: Bool
    @Binding var reasoningEffort: LCAgentReasoningEffort
    @Binding var autoCheckpoint: Bool
    @Binding var maxTurns: Int

    private var isAppleOnDevice: Bool {
        activeProvider == .appleFoundationModels
    }

    private var usesReasoningEffortOnly: Bool {
        switch activeProvider {
        case .openAI, .azureOpenAI, .xAI, .groq:
            return true
        case .anthropic, .gemini, .awsBedrock, .deepSeek, .openRouter, .mistral, .custom, .appleFoundationModels:
            return false
        }
    }

    private var isOpenAIOSeriesModel: Bool {
        guard activeProvider == .openAI || activeProvider == .azureOpenAI else { return false }
        let lower = selectedModelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "o1" || lower.hasPrefix("o1-")
            || lower == "o3" || lower.hasPrefix("o3-")
            || lower == "o4" || lower.hasPrefix("o4-")
    }

    var body: some View {
        Section {
            if !usesReasoningEffortOnly {
                Toggle(isOn: $enableThinking) {
                    Label("Extended Thinking", systemImage: "brain.head.profile")
                }
                .disabled(isAppleOnDevice)
            }

            Picker(selection: $reasoningEffort) {
                ForEach(LCAgentReasoningEffort.allCases) { effort in
                    if effort == .auto {
                        Text("\(effort.displayName) (Recommended)")
                            .tag(effort)
                    } else {
                        Text(effort.displayName)
                            .tag(effort)
                    }
                }
            } label: {
                Label("Reasoning Effort", systemImage: "gauge.with.dots.needle.67percent")
            }
            .disabled(isAppleOnDevice || (!usesReasoningEffortOnly && !enableThinking))

            if isAppleOnDevice {
                Label(
                    "Apple Foundation Models runs on-device without configurable Extended Thinking or Reasoning Effort.",
                    systemImage: "info.circle"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if usesReasoningEffortOnly {
                HStack(spacing: 8) {
                    if reasoningEffort == .auto {
                        LCAgentBadgePill("Recommended", systemImage: "sparkles", tint: .purple)
                    } else if reasoningEffort.isDisabled {
                        LCAgentBadgePill("Disabled", systemImage: "slash.circle", tint: .secondary)
                    }
                    Text(reasoningEffort.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(
                    isOpenAIOSeriesModel
                        ? "\(activeProvider.displayName) configures \(selectedModelID) via Reasoning Effort (o-series models always use internal reasoning)."
                        : "\(activeProvider.displayName) configures reasoning directly via Reasoning Effort rather than a separate Extended Thinking toggle."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if !enableThinking {
                Text("Enable Extended Thinking above to configure reasoning effort for \(activeProvider.displayName).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    if reasoningEffort == .auto {
                        LCAgentBadgePill("Recommended", systemImage: "sparkles", tint: .purple)
                    } else if reasoningEffort.isDisabled {
                        LCAgentBadgePill("Disabled", systemImage: "slash.circle", tint: .secondary)
                    }
                    Text(reasoningEffort.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("Thinking & Reasoning")
        } footer: {
            Text(
                isAppleOnDevice
                    ? "Switch to a cloud provider to configure Extended Thinking or Reasoning Effort."
                    : "Auto (Recommended) saves tokens by using each provider's native dynamic thinking: Anthropic Adaptive Thinking, Gemini dynamic budget (-1 / thinkingLevel), OpenAI model-aware effort, and OpenRouter unified reasoning."
            )
        }

        Section {
            Toggle(isOn: $autoCheckpoint) {
                Label("Auto-Checkpoint Before Edits", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
            }
            .disabled(isIncognito)

            if isIncognito {
                Label(
                    "Paused while Incognito Mode is active — automatic checkpoints are not written to disk.",
                    systemImage: "eye.slash"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Stepper(value: $maxTurns, in: 1...100, step: 5) {
                LabeledContent("Max Turns") {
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

// MARK: - MCP Servers Section

private struct LCAgentMCPServersSection: View {
    private let mcpManager = LCMCPClientManager.shared

    @State private var showAddSheet = false
    @State private var editingServer: LCMCPServerConfig? = nil
    @State private var inspectingServer: LCMCPServerConfig? = nil
    @State private var serverPendingDelete: LCMCPServerConfig? = nil

    private var hasEnabledServers: Bool {
        mcpManager.servers.contains(where: \.isEnabled)
    }

    var body: some View {
        Section {
            if mcpManager.servers.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "server.rack")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("No MCP Servers Configured")
                            .font(.subheadline.weight(.medium))
                        Text("Connect Streamable HTTP (MCP 2025-06-18) servers to give the agent external tools and resources.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            } else {
                ForEach(mcpManager.servers) { server in
                    LCAgentMCPServerRow(
                        server: server,
                        state: mcpManager.connectionStates[server.id] ?? .disconnected,
                        onToggleEnabled: { isEnabled in
                            mcpManager.setServerEnabled(id: server.id, isEnabled: isEnabled)
                            if isEnabled {
                                Task { await mcpManager.connectAndDiscover(serverId: server.id) }
                            }
                        },
                        onConnect: {
                            Task { await mcpManager.connectAndDiscover(serverId: server.id) }
                        },
                        onInspect: {
                            inspectingServer = server
                        },
                        onEdit: {
                            editingServer = server
                        },
                        onDelete: {
                            serverPendingDelete = server
                        }
                    )
                }
            }

            Button {
                showAddSheet = true
            } label: {
                Label("Add MCP Server", systemImage: "plus.circle.fill")
            }

            if hasEnabledServers {
                Button {
                    Task { await mcpManager.connectAllEnabled() }
                } label: {
                    Label("Connect & Discover All Enabled", systemImage: "bolt.horizontal.circle")
                }
            }
        } header: {
            Text("MCP Servers (Model Context Protocol)")
        } footer: {
            Text("Connected MCP tools are automatically exposed to the agent as mcp__<server>__<tool> (plus mcp_list_resources / mcp_read_resource). Auth tokens are stored in iOS Keychain and scrubbed from tool outputs.")
        }
        .sheet(isPresented: $showAddSheet) {
            LCAgentMCPServerEditorSheet(existingServer: nil)
        }
        .sheet(item: $editingServer) { server in
            LCAgentMCPServerEditorSheet(existingServer: server)
        }
        .sheet(item: $inspectingServer) { server in
            LCAgentMCPInspectorSheet(server: server)
        }
        .confirmationDialog(
            "Delete MCP Server?",
            isPresented: Binding(
                get: { serverPendingDelete != nil },
                set: { if !$0 { serverPendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = serverPendingDelete {
                Button("Delete \"\(target.name)\"", role: .destructive) {
                    mcpManager.deleteServer(id: target.id)
                    serverPendingDelete = nil
                }
            }
            Button("Cancel", role: .cancel) {
                serverPendingDelete = nil
            }
        } message: {
            Text("This removes the MCP server configuration and deletes its stored authentication token from the iOS Keychain.")
        }
    }
}

private struct LCAgentMCPServerRow: View {
    let server: LCMCPServerConfig
    let state: LCMCPConnectionState
    let onToggleEnabled: (Bool) -> Void
    let onConnect: () -> Void
    let onInspect: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    private var statusColor: Color {
        switch state {
        case .connected:
            return .green
        case .connecting:
            return .orange
        case .error:
            return .red
        case .disconnected:
            return .secondary
        }
    }

    private var hostPreview: String {
        if let parsed = URL(string: server.url), let host = parsed.host, !host.isEmpty {
            let portPart = parsed.port.map { ":\($0)" } ?? ""
            return "\(host)\(portPart)\(parsed.path)"
        }
        return server.url
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                if state.isConnecting {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 9, height: 9)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(server.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(server.transport.shortLabel)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.secondary.opacity(0.14), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                    Text(hostPreview)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Toggle("", isOn: Binding(
                    get: { server.isEnabled },
                    set: { onToggleEnabled($0) }
                ))
                .labelsHidden()
                .accessibilityLabel("Enable \(server.name)")
            }

            HStack(spacing: 12) {
                Text(state.statusSummary)
                    .font(.caption)
                    .foregroundStyle(state.errorMessage != nil ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .lineLimit(2)

                Spacer(minLength: 4)

                if server.isEnabled {
                    Button(state.isConnected ? "Refresh" : "Connect") {
                        onConnect()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderless)
                    .disabled(state.isConnecting)
                }

                if state.isConnected {
                    Button("Inspect") {
                        onInspect()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderless)
                }

                Menu {
                    Button {
                        onConnect()
                    } label: {
                        Label("Connect & Discover", systemImage: "bolt.horizontal")
                    }
                    .disabled(!server.isEnabled || state.isConnecting)

                    Button {
                        onInspect()
                    } label: {
                        Label("Inspect Tools & Resources", systemImage: "wrench.and.screwdriver")
                    }

                    Button {
                        onEdit()
                    } label: {
                        Label("Edit Server", systemImage: "pencil")
                    }

                    Divider()

                    Button(role: .destructive) {
                        onDelete()
                    } label: {
                        Label("Delete Server", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("More actions for \(server.name)")
            }
        }
        .padding(.vertical, 3)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("Delete", systemImage: "trash")
            }
            Button {
                onEdit()
            } label: {
                Label("Edit", systemImage: "pencil")
            }
            .tint(.blue)
        }
    }
}

private struct LCAgentMCPServerEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let mcpManager = LCMCPClientManager.shared

    let existingServer: LCMCPServerConfig?

    @State private var serverId: String
    @State private var name: String
    @State private var url: String
    @State private var transport: LCMCPTransportKind
    @State private var authMode: LCMCPAuthMode
    @State private var customHeaderName: String
    @State private var isEnabled: Bool
    @State private var tokenInput: String = ""
    @State private var revealToken: Bool = false
    @State private var hasStoredToken: Bool
    @State private var maskedTokenPreview: String?
    @State private var isTesting: Bool = false
    @State private var testStatusIsSuccess: Bool? = nil
    @State private var testStatusMessage: String? = nil
    @State private var saveErrorMessage: String? = nil

    init(existingServer: LCMCPServerConfig?) {
        self.existingServer = existingServer
        let id = existingServer?.id ?? UUID().uuidString
        _serverId = State(initialValue: id)
        _name = State(initialValue: existingServer?.name ?? "")
        _url = State(initialValue: existingServer?.url ?? "")
        _transport = State(initialValue: existingServer?.transport ?? .streamableHTTP)
        _authMode = State(initialValue: existingServer?.authMode ?? .none)
        _customHeaderName = State(initialValue: existingServer?.customHeaderName ?? "X-API-Key")
        _isEnabled = State(initialValue: existingServer?.isEnabled ?? true)
        _hasStoredToken = State(initialValue: existingServer != nil ? LCAgentKeychain.hasMCPToken(for: id) : false)
        _maskedTokenPreview = State(initialValue: existingServer != nil ? LCAgentKeychain.maskedMCPTokenPreview(for: id) : nil)
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func buildDraftConfig() -> LCMCPServerConfig {
        LCMCPServerConfig(
            id: serverId,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            slug: existingServer?.slug,
            url: url.trimmingCharacters(in: .whitespacesAndNewlines),
            transport: transport,
            authMode: authMode,
            customHeaderName: LCAgentKeychain.sanitizeHeaderName(customHeaderName, fallback: "X-API-Key"),
            isEnabled: isEnabled,
            createdAt: existingServer?.createdAt ?? Date()
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Server Details") {
                    TextField("Server Name (e.g. GitHub, Context7, Local Tools)", text: $name)
                        .textInputAutocapitalization(.words)
                    TextField("https://mcp.example.com/mcp", text: $url)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())

                    Toggle("Enabled", isOn: $isEnabled)
                }

                Section {
                    Picker("Authentication", selection: $authMode) {
                        ForEach(LCMCPAuthMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }

                    if authMode == .customHeader {
                        TextField("Header Name (e.g. X-API-Key)", text: $customHeaderName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.subheadline.monospaced())
                    }

                    if authMode.requiresToken {
                        HStack(spacing: 8) {
                            if revealToken {
                                TextField("Paste auth token", text: $tokenInput)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.subheadline.monospaced())
                            } else {
                                SecureField(hasStoredToken ? "Enter new token to replace saved" : "Paste auth token", text: $tokenInput)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.subheadline.monospaced())
                            }

                            Button {
                                revealToken.toggle()
                            } label: {
                                Image(systemName: revealToken ? "eye.slash" : "eye")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(revealToken ? "Hide token" : "Show token")
                        }

                        if hasStoredToken {
                            HStack {
                                Label(
                                    maskedTokenPreview.map { "Keychain: \($0)" } ?? "Token saved in Keychain",
                                    systemImage: "key.fill"
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                Spacer()
                                Button("Clear Token", role: .destructive) {
                                    LCAgentKeychain.deleteMCPToken(for: serverId)
                                    tokenInput = ""
                                    hasStoredToken = false
                                    maskedTokenPreview = nil
                                }
                                .font(.caption)
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                } header: {
                    Text("Authentication (Keychain)")
                } footer: {
                    Text("Supports HTTPS endpoints and LAN / localhost / Tailscale HTTP servers. Tokens are stored securely in the iOS Keychain.")
                }

                Section("Discovery Test") {
                    Button {
                        runTestDiscovery()
                    } label: {
                        HStack {
                            if isTesting {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Testing & Discovering…")
                            } else {
                                Label("Test & Discover Tools", systemImage: "antenna.radiowaves.left.and.right")
                            }
                        }
                    }
                    .disabled(isTesting || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if let statusMessage = testStatusMessage, let isSuccess = testStatusIsSuccess {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(isSuccess ? .green : .red)
                                .padding(.top, 1)
                            Text(statusMessage)
                                .font(.caption)
                                .foregroundStyle(isSuccess ? AnyShapeStyle(.primary) : AnyShapeStyle(.red))
                        }
                    }
                }
            }
            .navigationTitle(existingServer == nil ? "Add MCP Server" : "Edit MCP Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saveServer()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
            .alert("MCP Server", isPresented: Binding(
                get: { saveErrorMessage != nil },
                set: { if !$0 { saveErrorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(saveErrorMessage ?? "")
            }
        }
    }

    private func runTestDiscovery() {
        let draft = buildDraftConfig()
        let liveToken = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        isTesting = true
        testStatusMessage = nil
        testStatusIsSuccess = nil

        Task {
            let result = await mcpManager.testConnection(
                config: draft,
                tokenOverride: liveToken.isEmpty ? nil : liveToken
            )
            isTesting = false
            switch result {
            case .success(let discovery):
                let serverTitle = discovery.serverInfoName.map { " (\($0))" } ?? ""
                testStatusIsSuccess = true
                testStatusMessage = "Connected\(serverTitle): discovered \(discovery.tools.count) tool\(discovery.tools.count == 1 ? "" : "s") and \(discovery.resources.count) resource\(discovery.resources.count == 1 ? "" : "s")."
            case .failure(let error):
                testStatusIsSuccess = false
                testStatusMessage = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
            }
        }
    }

    private func saveServer() {
        let draft = buildDraftConfig()
        do {
            _ = try LCAgentWebTools.validateSafeExternalURL(draft.url)
        } catch {
            saveErrorMessage = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
            return
        }

        let trimmedToken = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if draft.authMode.requiresToken {
            if !trimmedToken.isEmpty {
                do {
                    try LCAgentKeychain.saveMCPToken(trimmedToken, for: draft.id)
                } catch {
                    saveErrorMessage = error.localizedDescription
                    return
                }
            }
        } else {
            LCAgentKeychain.deleteMCPToken(for: draft.id)
        }

        if existingServer == nil {
            mcpManager.addServer(draft)
        } else {
            mcpManager.updateServer(draft)
        }

        if draft.isEnabled {
            let targetId = draft.id
            Task { await mcpManager.connectAndDiscover(serverId: targetId) }
        }
        dismiss()
    }
}

private struct LCAgentMCPInspectorSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let mcpManager = LCMCPClientManager.shared

    let server: LCMCPServerConfig

    private var state: LCMCPConnectionState {
        mcpManager.connectionStates[server.id] ?? .disconnected
    }

    private var tools: [LCMCPToolSpec] {
        mcpManager.discoveredToolsByServer[server.id] ?? []
    }

    private var resources: [LCMCPResourceSpec] {
        mcpManager.discoveredResourcesByServer[server.id] ?? []
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Connection") {
                    LabeledContent("URL") {
                        Text(server.url)
                            .font(.caption.monospaced())
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Transport", value: server.transport.displayName)
                    LabeledContent("Status", value: state.statusSummary)
                }

                Section("Tools (\(tools.count))") {
                    if tools.isEmpty {
                        Text(state.isConnected ? "This MCP server exposed 0 tools." : "Connect to discover tools.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(tools) { tool in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(tool.exposedName)
                                    .font(.subheadline.monospaced().weight(.semibold))
                                if tool.originalName != tool.exposedName {
                                    Text("Original: \(tool.originalName)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                if !tool.description.isEmpty {
                                    Text(tool.description)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Section("Resources (\(resources.count))") {
                    if resources.isEmpty {
                        Text("No resources advertised by this server.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(resources) { resource in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(resource.name)
                                    .font(.subheadline.weight(.semibold))
                                Text(resource.uri)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                if let mime = resource.mimeType, !mime.isEmpty {
                                    Text(mime)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                if !resource.description.isEmpty {
                                    Text(resource.description)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle(server.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await mcpManager.connectAndDiscover(serverId: server.id) }
                    } label: {
                        if state.isConnecting {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(state.isConnecting || !server.isEnabled)
                    .accessibilityLabel("Reconnect and Refresh")
                }
            }
        }
    }
}

// MARK: - Live Web Search Section

private struct LCAgentWebSearchSection: View {
    private let mcpManager = LCMCPClientManager.shared

    @State private var draftConfig: LCWebSearchConfig = LCMCPClientManager.shared.webSearchConfig
    @State private var apiKeyInput: String = ""
    @State private var revealAPIKey: Bool = false
    @State private var hasStoredKey: Bool = false
    @State private var maskedKeyPreview: String? = nil
    @State private var showClearKeyConfirmation: Bool = false
    @State private var isTestingSearch: Bool = false
    @State private var testIsSuccess: Bool? = nil
    @State private var testSummary: String? = nil
    @State private var hasLoaded: Bool = false

    private var activeProvider: LCWebSearchProviderKind {
        draftConfig.provider
    }

    var body: some View {
        Section {
            Picker(selection: $draftConfig.provider) {
                ForEach(LCWebSearchProviderKind.allCases) { provider in
                    Text(provider.displayName).tag(provider)
                }
            } label: {
                Label("Search Provider", systemImage: "globe.americas.fill")
            }

            Stepper(value: $draftConfig.defaultMaxResults, in: 1...15) {
                LabeledContent("Default Max Results") {
                    Text("\(draftConfig.defaultMaxResults)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if activeProvider.requiresBaseURL {
                TextField("SearXNG Base URL (e.g. https://search.example.com)", text: $draftConfig.customBaseURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())
            }

            if activeProvider.requiresAPIKey || activeProvider.supportsOptionalAPIKey {
                HStack(spacing: 8) {
                    if revealAPIKey {
                        TextField(activeProvider.apiKeyPlaceholder, text: $apiKeyInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.subheadline.monospaced())
                    } else {
                        SecureField(
                            hasStoredKey ? "Enter new key to replace saved" : activeProvider.apiKeyPlaceholder,
                            text: $apiKeyInput
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                    }

                    Button {
                        revealAPIKey.toggle()
                    } label: {
                        Image(systemName: revealAPIKey ? "eye.slash" : "eye")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(revealAPIKey ? "Hide API key" : "Show API key")
                }

                HStack(spacing: 12) {
                    Button {
                        saveSearchAPIKey()
                    } label: {
                        Label("Save Key", systemImage: "key.fill")
                    }
                    .buttonStyle(.borderless)
                    .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Spacer()

                    if hasStoredKey {
                        Text(maskedKeyPreview ?? "Saved")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)

                        Button("Clear", role: .destructive) {
                            showClearKeyConfirmation = true
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                    }
                }
            }

            Button {
                runTestSearch()
            } label: {
                HStack {
                    if isTestingSearch {
                        ProgressView()
                            .controlSize(.small)
                        Text("Testing \(activeProvider.shortName) Search…")
                    } else {
                        Label("Test Search", systemImage: "magnifyingglass.circle.fill")
                    }
                }
            }
            .disabled(isTestingSearch)

            if let summary = testSummary, let isSuccess = testIsSuccess {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(isSuccess ? .green : .red)
                        .padding(.top, 1)
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(isSuccess ? AnyShapeStyle(.primary) : AnyShapeStyle(.red))
                        .lineLimit(4)
                }
            }
        } header: {
            Text("Live Web Search")
        } footer: {
            Text(activeProvider.descriptionText)
        }
        .confirmationDialog(
            "Clear \(activeProvider.shortName) API Key?",
            isPresented: $showClearKeyConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear API Key", role: .destructive) {
                LCAgentKeychain.deleteWebSearchAPIKey(for: activeProvider)
                apiKeyInput = ""
                refreshKeyStatus()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the saved \(activeProvider.shortName) search API key from the iOS Keychain.")
        }
        .onAppear {
            if !hasLoaded {
                draftConfig = mcpManager.webSearchConfig
                refreshKeyStatus()
                hasLoaded = true
            }
        }
        .onChange(of: draftConfig.provider) { _, _ in
            guard hasLoaded else { return }
            apiKeyInput = ""
            revealAPIKey = false
            testSummary = nil
            testIsSuccess = nil
            refreshKeyStatus()
            mcpManager.updateWebSearchConfig(draftConfig)
        }
        .onChange(of: draftConfig.defaultMaxResults) { _, _ in
            guard hasLoaded else { return }
            mcpManager.updateWebSearchConfig(draftConfig)
        }
        .onChange(of: draftConfig.customBaseURL) { _, _ in
            guard hasLoaded else { return }
            mcpManager.updateWebSearchConfig(draftConfig)
        }
    }

    private func refreshKeyStatus() {
        hasStoredKey = LCAgentKeychain.hasWebSearchAPIKey(for: activeProvider)
        maskedKeyPreview = LCAgentKeychain.maskedWebSearchAPIKeyPreview(for: activeProvider)
    }

    private func saveSearchAPIKey() {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try LCAgentKeychain.saveWebSearchAPIKey(trimmed, for: activeProvider)
            apiKeyInput = ""
            refreshKeyStatus()
            testIsSuccess = true
            testSummary = "Saved \(activeProvider.shortName) API key to Keychain."
        } catch {
            testIsSuccess = false
            testSummary = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
        }
    }

    private func runTestSearch() {
        mcpManager.updateWebSearchConfig(draftConfig)
        let liveKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let configSnapshot = draftConfig
        isTestingSearch = true
        testSummary = nil
        testIsSuccess = nil

        Task {
            let started = Date()
            let outcome = await LCAgentWebTools.performWebSearch(
                query: "Swift 6 structured concurrency",
                maxResults: 3,
                domain: nil,
                configOverride: configSnapshot,
                apiKeyOverride: liveKey.isEmpty ? nil : liveKey
            )
            let latencyMs = max(1, Int(Date().timeIntervalSince(started) * 1000))
            isTestingSearch = false
            testIsSuccess = !outcome.isError
            let firstLines = outcome.content
                .split(separator: "\n")
                .prefix(4)
                .joined(separator: "\n")
            if outcome.isError {
                testSummary = "\(firstLines) (\(latencyMs) ms)"
            } else {
                testSummary = "Success (\(latencyMs) ms):\n\(firstLines)"
            }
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
