//
//  LCAgentSessionManager+ConfigAndModels.swift
//  LiveContainerSwiftUI
//
//  Provider configuration, Keychain credential tracking, model catalog refresh, and fallback resolution.
//

import Foundation

extension LCAgentSessionManager {
    // MARK: - Public Configuration, Credentials & Models

    var activeModelOption: LCAgentModelOption? {
        let modelID = config.selectedModelID
        return availableModels.first(where: { $0.id == modelID })
            ?? config.activeProvider.fallbackModels.first(where: { $0.id == modelID })
    }

    var activeContextWindow: Int {
        activeModelOption?.contextWindow
            ?? config.activeProvider.fallbackModels.first?.contextWindow
            ?? 128_000
    }

    private var lastUsageMessageIndex: Int? {
        currentThread.messages.lastIndex { message in
            guard let usage = message.usage else { return false }
            return usage.inputTokens > 0 || usage.outputTokens > 0
        }
    }

    var lastTurnUsage: LCAgentTokenUsage? {
        lastUsageMessageIndex.flatMap { currentThread.messages[$0].usage }
    }

    var isActiveContextEstimated: Bool {
        guard !currentThread.messages.isEmpty else { return false }
        guard let idx = lastUsageMessageIndex else { return true }
        return idx + 1 < currentThread.messages.count
    }

    var activeContextTokens: Int {
        if let idx = lastUsageMessageIndex, let last = currentThread.messages[idx].usage {
            let base = last.inputTokens + last.outputTokens
            guard idx + 1 < currentThread.messages.count else { return base }
            let trailing = Array(currentThread.messages[(idx + 1)...])
            return base + Self.estimateTokenCount(trailing)
        }
        guard !currentThread.messages.isEmpty else { return 0 }
        return Self.estimateTokenCount(currentThread.messages)
    }

    var lastTurnCacheReadTokens: Int {
        guard let last = lastTurnUsage else { return 0 }
        return max(0, max(last.cacheReadTokens, last.cachedTokens))
    }

    var lastTurnCacheHitPercent: Int {
        guard let last = lastTurnUsage, last.inputTokens > 0 else { return 0 }
        let cached = lastTurnCacheReadTokens
        guard cached > 0 else { return 0 }
        return min(100, Int((Double(cached) / Double(last.inputTokens) * 100.0).rounded()))
    }

    var currentThreadCacheReadTokens: Int {
        currentThread.messages.reduce(0) { total, message in
            guard let usage = message.usage else { return total }
            let cacheReads = max(usage.cacheReadTokens, usage.cachedTokens)
            return total + max(0, cacheReads)
        }
    }

    var currentThreadCacheWriteTokens: Int {
        currentThread.messages.reduce(0) { total, message in
            total + max(0, message.usage?.cacheWriteTokens ?? 0)
        }
    }

    var currentThreadReasoningTokens: Int {
        currentThread.messages.reduce(0) { total, message in
            total + max(0, message.usage?.reasoningTokens ?? 0)
        }
    }

    var currentThreadCostUSD: Double {
        currentThread.messages.reduce(0.0) { total, message in
            total + max(0.0, message.usage?.costUSD ?? 0.0)
        }
    }

    func hasCredentials(for provider: LCAgentProviderKind) -> Bool {
        providerCredentialsMap[provider] ?? false
    }

    func notifyCredentialsChanged() {
        credentialsRefreshGeneration &+= 1
        let generation = credentialsRefreshGeneration
        let targetConfig = config
        Task { @MainActor [weak self] in
            let (map, activeConfigured) = await Task.detached(priority: .userInitiated) {
                Self.computeAllCredentialsSnapshot(for: targetConfig)
            }.value
            guard let self, self.credentialsRefreshGeneration == generation else { return }
            if self.providerCredentialsMap != map {
                self.providerCredentialsMap = map
            }
            if self.hasConfiguredCredentials != activeConfigured {
                self.hasConfiguredCredentials = activeConfigured
            }
            self.credentialsRevision &+= 1
        }
    }

    func reloadAll() {
        ensureLoaded()
        reloadGeneration &+= 1
        let generation = reloadGeneration
        let currentThreadID = currentThread.id
        let isCurrentlyRunning = isRunning
        let persistence = persistenceActor
        let priorInitialTask = initialLoadTask

        Task { @MainActor [weak self] in
            if let priorInitialTask {
                await priorInitialTask.value
            }
            await persistence.flushNow()
            let reloaded = await Task.detached(priority: .userInitiated) { () -> (
                config: LCAgentProviderConfig,
                diskCache: [String: LCAgentCachedModelCatalogEntry],
                projects: [LCStudioProjectInfo],
                summaries: [LCAgentSessionSummary],
                reloadedThread: LCAgentSessionThread?,
                credentialsMap: [LCAgentProviderKind: Bool],
                activeConfigured: Bool
            ) in
                let loadedConfig = Self.loadConfigFromDisk()
                let diskCache = Self.loadModelCatalogCacheFromDisk()
                let loadedProjects = LCStudioProjectStore.listProjects()
                let loadedSummaries = Self.loadSessionSummariesFromDisk()
                var reloadedThread: LCAgentSessionThread? = nil
                if !isCurrentlyRunning, var thread = Self.loadThreadFromDisk(id: currentThreadID) {
                    if Self.hasUnansweredToolCalls(in: thread.messages) {
                        thread.wasInterrupted = true
                    }
                    reloadedThread = thread
                }
                let (credMap, activeConfigured) = Self.computeAllCredentialsSnapshot(for: loadedConfig)
                return (loadedConfig, diskCache, loadedProjects, loadedSummaries, reloadedThread, credMap, activeConfigured)
            }.value

            guard let self, self.reloadGeneration == generation else { return }

            let oldCacheKey = self.config.modelCatalogCacheKey
            self.config = reloaded.config

            for (key, entry) in reloaded.diskCache {
                if let existing = self.modelCatalogCache[key] {
                    if entry.fetchedAt > existing.fetchedAt {
                        self.modelCatalogCache[key] = entry
                    }
                } else {
                    self.modelCatalogCache[key] = entry
                }
            }

            if reloaded.config.modelCatalogCacheKey != oldCacheKey || self.availableModels.isEmpty {
                self.applyCachedOrFallbackModels(for: reloaded.config)
            }

            if self.providerCredentialsMap != reloaded.credentialsMap {
                self.providerCredentialsMap = reloaded.credentialsMap
            }
            if self.hasConfiguredCredentials != reloaded.activeConfigured {
                self.hasConfiguredCredentials = reloaded.activeConfigured
            }
            self.credentialsRevision &+= 1

            self.projects = reloaded.projects
            if let activeId = self.activeProjectId,
               !reloaded.projects.contains(where: { $0.id == activeId }) {
                self.activeProjectId = reloaded.projects.first?.id
            } else if self.activeProjectId == nil {
                self.activeProjectId = reloaded.projects.first?.id
            }

            self.sessions = reloaded.summaries

            if !self.isRunning && !self.isIncognito, let reloadedThread = reloaded.reloadedThread, reloadedThread.id == self.currentThread.id {
                self.currentThread = reloadedThread
                self.lastErrorKind = reloadedThread.lastError.map {
                    LCAgentError.classifyErrorKind(fromMessage: $0)
                }
            }
            self.hasCompletedInitialLoad = true
            self.refreshStatusSummary()
        }
    }

    func saveConfig(_ newConfig: LCAgentProviderConfig, refreshCatalogIfChanged: Bool = false) {
        ensureLoaded()
        didMutateConfigBeforeLoad = true
        let oldCacheKey = config.modelCatalogCacheKey
        self.config = newConfig
        let persistence = persistenceActor
        Task {
            await persistence.saveConfig(newConfig)
        }
        notifyCredentialsChanged()

        let newCacheKey = newConfig.modelCatalogCacheKey
        if newCacheKey != oldCacheKey {
            modelsFetchTask?.cancel()
            modelsFetchTask = nil
            modelsFetchGeneration &+= 1
            isLoadingModels = false

            applyCachedOrFallbackModels(for: newConfig)

            if refreshCatalogIfChanged {
                let expectedCacheKey = newCacheKey
                let expectedGeneration = modelsFetchGeneration
                Task { @MainActor [weak self] in
                    guard let self,
                          self.config.modelCatalogCacheKey == expectedCacheKey,
                          self.modelsFetchGeneration == expectedGeneration else {
                        return
                    }
                    await self.refreshModels(force: false)
                }
            }
        }

        refreshStatusSummary()
    }

    func refreshModels(
        configOverride: LCAgentProviderConfig? = nil,
        credentialOverride: LCAgentCredentialOverride? = nil,
        force: Bool = false
    ) async {
        await waitUntilLoaded()
        modelsFetchTask?.cancel()
        modelsFetchTask = nil
        modelsFetchGeneration &+= 1
        let generation = modelsFetchGeneration
        let targetConfig = configOverride ?? self.config
        let targetCacheKey = targetConfig.modelCatalogCacheKey

        if !force,
           credentialOverride == nil,
           let cached = modelCatalogCache[targetCacheKey],
           !cached.models.isEmpty,
           Date().timeIntervalSince(cached.fetchedAt) < Self.modelCatalogFreshnessInterval {
            isLoadingModels = false
            availableModels = cached.models
            isUsingFallbackModels = false
            modelFetchError = nil
            lastModelsFetchedAt = cached.fetchedAt
            return
        }

        isLoadingModels = true
        modelFetchError = nil

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await LCAgentLLMClient.fetchModelCatalog(
                    config: targetConfig,
                    credentialOverride: credentialOverride
                )
                guard !Task.isCancelled, self.modelsFetchGeneration == generation else { return }

                if !result.isFallback && !result.models.isEmpty {
                    let entry = LCAgentCachedModelCatalogEntry(
                        models: result.models,
                        fetchedAt: result.fetchedAt
                    )
                    self.modelCatalogCache[targetCacheKey] = entry
                    let cacheSnapshot = self.modelCatalogCache
                    let persistence = self.persistenceActor
                    Task {
                        await persistence.saveModelCatalogCache(cacheSnapshot)
                    }

                    self.availableModels = result.models
                    self.isUsingFallbackModels = false
                    self.modelFetchError = nil
                    self.lastModelsFetchedAt = result.fetchedAt
                } else {
                    let scrubbedError = result.fetchError.map { LCAgentKeychain.scrubSecrets(from: $0) }
                    if !force,
                       let cached = self.modelCatalogCache[targetCacheKey],
                       !cached.models.isEmpty {
                        self.availableModels = cached.models
                        self.isUsingFallbackModels = false
                        self.modelFetchError = scrubbedError
                        self.lastModelsFetchedAt = cached.fetchedAt
                    } else {
                        self.availableModels = result.models.isEmpty
                            ? targetConfig.activeProvider.fallbackModels
                            : result.models
                        self.isUsingFallbackModels = true
                        self.modelFetchError = scrubbedError
                        if force {
                            self.lastModelsFetchedAt = nil
                        }
                    }
                }
            } catch is CancellationError {
                return
            } catch LCAgentError.cancelled {
                return
            } catch {
                guard !Task.isCancelled, self.modelsFetchGeneration == generation else { return }
                let scrubbed = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
                self.modelFetchError = scrubbed
                self.isUsingFallbackModels = true
                self.availableModels = targetConfig.activeProvider.fallbackModels
            }
        }

        modelsFetchTask = task
        await task.value
        if modelsFetchGeneration == generation {
            isLoadingModels = false
            modelsFetchTask = nil
        }
    }

    func applyFetchedModels(_ models: [LCAgentModelOption], for targetConfig: LCAgentProviderConfig) {
        ensureLoaded()
        guard !models.isEmpty else { return }
        let now = Date()
        let cacheKey = targetConfig.modelCatalogCacheKey
        modelCatalogCache[cacheKey] = LCAgentCachedModelCatalogEntry(models: models, fetchedAt: now)
        let cacheSnapshot = modelCatalogCache
        let persistence = persistenceActor
        Task {
            await persistence.saveModelCatalogCache(cacheSnapshot)
        }

        if cacheKey == config.modelCatalogCacheKey || targetConfig.activeProvider == config.activeProvider {
            availableModels = models
            isUsingFallbackModels = false
            modelFetchError = nil
            lastModelsFetchedAt = now
        }
    }

    func selectProviderAndModel(provider: LCAgentProviderKind, modelID: String) {
        var updated = config
        updated.activeProvider = provider
        updated.selectedModelID = modelID
        saveConfig(updated, refreshCatalogIfChanged: true)
    }

    func applyCachedOrFallbackModels(for targetConfig: LCAgentProviderConfig) {
        if let cached = modelCatalogCache[targetConfig.modelCatalogCacheKey], !cached.models.isEmpty {
            availableModels = cached.models
            isUsingFallbackModels = false
            modelFetchError = nil
            lastModelsFetchedAt = cached.fetchedAt
        } else {
            availableModels = targetConfig.activeProvider.fallbackModels
            isUsingFallbackModels = true
            modelFetchError = nil
            lastModelsFetchedAt = nil
        }
    }

    nonisolated static func computeAllCredentialsSnapshot(
        for config: LCAgentProviderConfig
    ) -> (map: [LCAgentProviderKind: Bool], activeConfigured: Bool) {
        var map: [LCAgentProviderKind: Bool] = [:]
        map.reserveCapacity(LCAgentProviderKind.allCases.count)
        for provider in LCAgentProviderKind.allCases {
            map[provider] = computeCredentialsConfigured(for: provider, config: config)
        }
        let activeConfigured = computeActiveCredentialsConfigured(config: config, map: map)
        return (map, activeConfigured)
    }

    nonisolated static func computeCredentialsConfigured(
        for provider: LCAgentProviderKind,
        config: LCAgentProviderConfig
    ) -> Bool {
        switch provider {
        case .appleFoundationModels:
            return true
        case .awsBedrock:
            if config.awsAuthMode == .awsSigV4 {
                return LCAgentKeychain.hasAWSCredentials()
            }
            return provider == config.activeProvider
                ? LCAgentKeychain.hasAPIKey(for: config)
                : LCAgentKeychain.hasAPIKey(for: .awsBedrock)
        case .azureOpenAI:
            return (provider == config.activeProvider
                    ? LCAgentKeychain.hasAPIKey(for: config)
                    : LCAgentKeychain.hasAPIKey(for: .azureOpenAI))
                && !config.azureEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .custom:
            switch config.customAuthMode {
            case .none:
                return true
            case .oauthPKCE:
                return LCAgentKeychain.hasOAuthToken(account: config.keychainOAuthAccount)
            case .bearer, .xAPIKey, .customHeader:
                let trimmedBase = config.customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmedBase.isEmpty || (provider == config.activeProvider
                    ? LCAgentKeychain.hasAPIKey(for: config)
                    : LCAgentKeychain.hasAPIKey(for: .custom))
            case .awsSigV4:
                return LCAgentKeychain.hasAWSCredentials()
            }
        case .anthropic, .openAI, .gemini, .deepSeek, .openRouter, .xAI, .groq, .mistral:
            return provider == config.activeProvider
                ? LCAgentKeychain.hasAPIKey(for: config)
                : LCAgentKeychain.hasAPIKey(for: provider)
        }
    }

    nonisolated private static func computeActiveCredentialsConfigured(
        config: LCAgentProviderConfig,
        map: [LCAgentProviderKind: Bool]
    ) -> Bool {
        switch config.activeProvider {
        case .appleFoundationModels:
            return true
        case .awsBedrock:
            return map[.awsBedrock] ?? false
        case .azureOpenAI:
            return map[.azureOpenAI] ?? false
        case .custom:
            switch config.customAuthMode {
            case .none:
                return true
            case .oauthPKCE:
                return LCAgentKeychain.hasOAuthToken(account: "custom")
            case .bearer, .xAPIKey, .customHeader:
                return !config.resolvedBaseURL.isEmpty
            case .awsSigV4:
                return LCAgentKeychain.hasAWSCredentials()
            }
        case .anthropic, .openAI, .gemini, .deepSeek, .openRouter, .xAI, .groq, .mistral:
            return map[config.activeProvider] ?? false
        }
    }

    private static let modelCatalogFreshnessInterval: TimeInterval = 5 * 60

    private var isAppleOnDeviceMode: Bool {
        config.activeWireFormat == .appleOnDevice || config.activeProvider == .appleFoundationModels
    }

    func resolvedFallbackConfigIfReady(for targetConfig: LCAgentProviderConfig? = nil) -> LCAgentProviderConfig? {
        let baseConfig = targetConfig ?? config
        guard let candidate = baseConfig.resolvedForFallback() else { return nil }
        guard candidate.activeProvider != .appleFoundationModels,
              candidate.activeWireFormat != .appleOnDevice else {
            return nil
        }
        guard Self.computeCredentialsConfigured(for: candidate.activeProvider, config: candidate) else {
            return nil
        }
        if candidate.resolvedBaseURL.isEmpty {
            return nil
        }
        return candidate
    }

    func resolvedContextWindow(for targetConfig: LCAgentProviderConfig? = nil) -> Int {
        guard let targetConfig else {
            return activeContextWindow
        }
        let modelID = targetConfig.selectedModelID
        if let option = availableModels.first(where: { $0.id == modelID })
            ?? targetConfig.activeProvider.fallbackModels.first(where: { $0.id == modelID }) {
            return option.contextWindow
        }
        return targetConfig.activeProvider.fallbackModels.first?.contextWindow ?? activeContextWindow
    }
}
