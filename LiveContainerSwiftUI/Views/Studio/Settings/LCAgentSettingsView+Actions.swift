//
//  LCAgentSettingsView+Actions.swift
//  LiveContainerSwiftUI
//
//  Computed helpers, Keychain credential persistence, live connection testing, and PKCE OAuth actions for LCAgentSettingsView.
//

import SwiftUI

extension LCAgentSettingsView {
    // MARK: - Helpers

    var displayedActiveModelID: String {
        let trimmed = customModelIDDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? draftConfig.selectedModelID : trimmed
    }

    var resolvedModels: [LCAgentModelOption] {
        let fetched = manager.availableModels.filter { $0.provider == draftConfig.activeProvider }
        return fetched.isEmpty ? draftConfig.activeProvider.fallbackModels : fetched
    }

    var resolvedFallbackModels: [LCAgentModelOption] {
        guard let provider = draftConfig.fallbackProvider ?? (draftConfig.activeProvider == .appleFoundationModels ? nil : draftConfig.activeProvider) else {
            return []
        }
        let fetched = manager.availableModels.filter { $0.provider == provider }
        return fetched.isEmpty ? provider.fallbackModels : fetched
    }

    var fallbackProviderHasCredentials: Bool {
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

    var clearKeyDialogTitle: String {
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

    var clearKeyButtonTitle: String {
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

    var activeExtraHeadersBinding: Binding<[LCAgentExtraHeader]> {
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

    func flushCustomModelIDToDraft() {
        let trimmed = customModelIDDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            draftConfig.selectedModelByProvider.removeValue(forKey: draftConfig.activeProvider.rawValue)
        } else {
            draftConfig.selectedModelByProvider[draftConfig.activeProvider.rawValue] = trimmed
        }
    }

    func normalizedDraftConfig() -> LCAgentProviderConfig {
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

    func liveCredentialOverride() -> LCAgentCredentialOverride {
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

    func liveSecretOverrideIfAny() -> LCAgentCredentialOverride? {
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

    func refreshKeychainIndicators() {
        let provider = draftConfig.activeProvider
        hasStoredKey = LCAgentKeychain.hasAPIKey(for: provider)
        maskedKeyPreview = LCAgentKeychain.maskedAPIKeyPreview(for: provider)
        hasStoredAWSCredentials = LCAgentKeychain.hasAWSCredentials()
        maskedAWSAccessKeyPreview = LCAgentKeychain.maskedAWSAccessKeyPreview()
        hasStoredOAuthToken = LCAgentKeychain.hasOAuthToken(account: "custom")
    }

    func commitPendingChangesAndPersist() {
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

    func saveAWSCredentials() {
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

    func clearAWSCredentials() {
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

    func saveAPIKey() {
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

    func clearAPIKey() {
        LCAgentKeychain.deleteAPIKey(for: draftConfig.activeProvider)
        apiKeyInput = ""
        revealAPIKey = false
        refreshKeychainIndicators()
        manager.notifyCredentialsChanged()
        connectionBanner = nil
    }

    func cancelInFlightConnectionTestsAndOAuth() {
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

    func pruneBlankExtraHeaders(for provider: LCAgentProviderKind) {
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

    func startTestConnection() {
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

    func startOAuthLoginTask() {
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

    func signOutOAuth() {
        LCAgentKeychain.deleteOAuthTokens(account: "custom")
        refreshKeychainIndicators()
        manager.notifyCredentialsChanged()
        connectionBanner = nil
    }
}
