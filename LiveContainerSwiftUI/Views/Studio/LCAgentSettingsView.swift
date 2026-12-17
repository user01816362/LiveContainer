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
                    fallbackProvider: $draftConfig.fallbackProvider,
                    fallbackModelId: $draftConfig.fallbackModelId,
                    availableModels: resolvedFallbackModels,
                    onPersist: {
                        manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
                    }
                )

                LCAgentBehaviorSettingsSection(
                    enableThinking: $draftConfig.enableThinking,
                    reasoningEffort: $draftConfig.reasoningEffort,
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
                    draftConfig = manager.config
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
            .onChange(of: draftConfig.enableThinking) { _, _ in
                guard hasAppeared else { return }
                manager.saveConfig(normalizedDraftConfig(), refreshCatalogIfChanged: false)
            }
            .onChange(of: draftConfig.reasoningEffort) { _, _ in
                guard hasAppeared else { return }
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
        let provider = draftConfig.fallbackProvider ?? draftConfig.activeProvider
        let fetched = manager.availableModels.filter { $0.provider == provider }
        return fetched.isEmpty ? provider.fallbackModels : fetched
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
    @Binding var organization: String
    @Binding var project: String

    @State private var showOrgProject = false

    private var hasOrgOrProject: Bool {
        !organization.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Section {
            Toggle("Use Responses API (/v1/responses)", isOn: $useResponsesAPI)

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

            VStack(alignment: .leading, spacing: 4) {
                Text("Custom ID")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(defaultModelPlaceholder, text: $customModelIDDraft, axis: .vertical)
                    .lineLimit(1...3)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())
                    .accessibilityLabel("Custom Model ID")
            }

            Button(action: onRefreshModels) {
                Label("Refresh Model Catalog", systemImage: "arrow.clockwise")
            }
            .disabled(isLoadingModels)
        } header: {
            Text("Model")
        } footer: {
            Text("Leave Custom ID blank to fall back to the provider's default model, or browse live models above.")
        }
    }
}

// MARK: - Fallback Model Section

private struct LCAgentFallbackModelSection: View {
    @Binding var fallbackProvider: LCAgentProviderKind?
    @Binding var fallbackModelId: String
    let availableModels: [LCAgentModelOption]
    let onPersist: () -> Void

    private var trimmedModelID: String {
        fallbackModelId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        Section {
            Picker("Provider", selection: $fallbackProvider) {
                Text("Same as primary")
                    .tag(Optional<LCAgentProviderKind>.none)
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
                    TextField("Model ID (optional)", text: $fallbackModelId)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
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

    private var providerModels: [LCAgentModelOption] {
        let fetched = manager.availableModels.filter { $0.provider == config.activeProvider }
        return fetched.isEmpty ? config.activeProvider.fallbackModels : fetched
    }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredModels: [LCAgentModelOption] {
        if trimmedSearch.isEmpty {
            return providerModels
        }
        return providerModels.filter { model in
            model.displayName.localizedCaseInsensitiveContains(trimmedSearch)
            || model.id.localizedCaseInsensitiveContains(trimmedSearch)
        }
    }

    private var hasExactModelMatch: Bool {
        guard !trimmedSearch.isEmpty else { return true }
        return providerModels.contains { $0.id.caseInsensitiveCompare(trimmedSearch) == .orderedSame }
    }

    var body: some View {
        NavigationStack {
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
            }
            .listStyle(.insetGrouped)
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
    @Binding var enableThinking: Bool
    @Binding var reasoningEffort: LCAgentReasoningEffort
    @Binding var autoCheckpoint: Bool
    @Binding var maxTurns: Int

    var body: some View {
        Section {
            Toggle(isOn: $enableThinking) {
                Label("Extended Thinking", systemImage: "brain.head.profile")
            }

            if enableThinking {
                Picker(selection: $reasoningEffort) {
                    ForEach(LCAgentReasoningEffort.allCases, id: \.self) { effort in
                        Text(effort.displayName).tag(effort)
                    }
                } label: {
                    Label("Reasoning Effort", systemImage: "gauge.with.dots.needle.67percent")
                }
            }

            Toggle(isOn: $autoCheckpoint) {
                Label("Auto-Checkpoint Before Edits", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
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
