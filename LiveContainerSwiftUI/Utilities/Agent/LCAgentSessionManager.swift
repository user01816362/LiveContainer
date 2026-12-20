//
//  LCAgentSessionManager.swift
//  LiveContainerSwiftUI
//
//  MainActor Observable orchestrator for LiveContainer's on-device AI Agent:
//  multi-turn streaming execution, live write previews, mid-run steering,
//  structured ask_user pauses, non-destructive context compaction, isolated
//  Fresh Eyes code review, APFS checkpoints, and iOS 26/27 BGContinuedProcessingTask
//  plus local notification support.
//

import Foundation
import Observation

#if canImport(BackgroundTasks)
import BackgroundTasks
#endif

#if canImport(UserNotifications)
import UserNotifications
#endif

#if canImport(UIKit)
import UIKit
#endif

private struct LCAgentCachedModelCatalogEntry: Codable, Equatable, Sendable {
    let models: [LCAgentModelOption]
    let fetchedAt: Date
}

private struct LCAgentInitialHydrationSnapshot: Sendable {
    let config: LCAgentProviderConfig
    let catalogCache: [String: LCAgentCachedModelCatalogEntry]
    let projects: [LCStudioProjectInfo]
    let summaries: [LCAgentSessionSummary]
    let latestThread: LCAgentSessionThread?
    let credentialsMap: [LCAgentProviderKind: Bool]
    let activeCredentialsConfigured: Bool
}

/// Dedicated background serial actor for debounced thread persistence and atomic disk I/O.
private actor LCAgentDiskPersistenceActor {
    private var pendingThreads: [UUID: LCAgentSessionThread] = [:]
    private var pendingSummaries: [LCAgentSessionSummary]? = nil
    private var debounceTask: Task<Void, Never>? = nil

    private static let debounceNanoseconds: UInt64 = 250_000_000 // ~250 ms

    func enqueueThread(
        _ thread: LCAgentSessionThread,
        summaries: [LCAgentSessionSummary],
        immediate: Bool
    ) {
        pendingThreads[thread.id] = thread
        pendingSummaries = summaries

        if immediate {
            debounceTask?.cancel()
            debounceTask = nil
            writePendingNow()
        } else {
            debounceTask?.cancel()
            debounceTask = Task {
                try? await Task.sleep(nanoseconds: Self.debounceNanoseconds)
                guard !Task.isCancelled else { return }
                self.flushFromDebounceTimer()
            }
        }
    }

    func saveSummaries(_ summaries: [LCAgentSessionSummary]) {
        pendingSummaries = summaries
        LCAgentSessionManager.saveSessionSummariesToDisk(summaries)
        pendingSummaries = nil
    }

    func saveConfig(_ config: LCAgentProviderConfig) {
        LCAgentSessionManager.saveConfigToDisk(config)
    }

    func saveModelCatalogCache(_ cache: [String: LCAgentCachedModelCatalogEntry]) {
        LCAgentSessionManager.saveModelCatalogCacheToDisk(cache)
    }

    func deleteThreadFile(id: UUID) {
        pendingThreads.removeValue(forKey: id)
        let url = LCAgentSessionManager.threadFileURL(for: id)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
        }
    }

    func loadThread(id: UUID) -> LCAgentSessionThread? {
        if let pending = pendingThreads[id] {
            return pending
        }
        return LCAgentSessionManager.loadThreadFromDisk(id: id)
    }

    func renameStoredSession(id: UUID, title: String, updatedAt: Date) -> LCAgentSessionSummary? {
        if var pending = pendingThreads[id] {
            pending.title = title
            pending.updatedAt = updatedAt
            pendingThreads[id] = pending
            LCAgentSessionManager.saveThreadToDisk(pending)
            pendingThreads.removeValue(forKey: id)
            return pending.summary
        }
        if var loaded = LCAgentSessionManager.loadThreadFromDisk(id: id) {
            loaded.title = title
            loaded.updatedAt = updatedAt
            LCAgentSessionManager.saveThreadToDisk(loaded)
            return loaded.summary
        }
        return nil
    }

    func flushNow() {
        debounceTask?.cancel()
        debounceTask = nil
        writePendingNow()
    }

    private func flushFromDebounceTimer() {
        debounceTask = nil
        writePendingNow()
    }

    private func writePendingNow() {
        if !pendingThreads.isEmpty {
            let threads = pendingThreads
            pendingThreads.removeAll(keepingCapacity: true)
            for thread in threads.values {
                LCAgentSessionManager.saveThreadToDisk(thread)
            }
        }
        if let summaries = pendingSummaries {
            pendingSummaries = nil
            LCAgentSessionManager.saveSessionSummariesToDisk(summaries)
        }
    }
}

@MainActor
@Observable
final class LCAgentSessionManager {
    static let shared = LCAgentSessionManager()

    // MARK: - Observed Public State

    var config: LCAgentProviderConfig
    private(set) var sessions: [LCAgentSessionSummary] = []
    private(set) var currentThread: LCAgentSessionThread
    private(set) var isIncognito: Bool = false
    private(set) var projects: [LCStudioProjectInfo] = []
    var activeProjectId: String?

    private(set) var isRunning = false
    private(set) var runStartedAt: Date? = nil
    private(set) var currentTurnIndex: Int = 0
    private(set) var lastErrorKind: LCAgentErrorKind? = nil
    private(set) var phaseText = "Ready"
    private(set) var detailText = ""
    private(set) var liveText = ""
    private(set) var liveThinking = ""
    private(set) var liveWritePreview: LCAgentLiveWritePreview? = nil

    private(set) var queuedSteers: [LCAgentQueuedSteer] = []
    private(set) var pendingQuestions: [LCAgentQuestion] = []
    var reviewFindings: [LCAgentReviewFinding] = []
    private(set) var isReviewing = false

    private(set) var availableModels: [LCAgentModelOption] = []
    private(set) var isUsingFallbackModels = true
    private(set) var modelFetchError: String? = nil
    private(set) var lastModelsFetchedAt: Date? = nil
    private(set) var isLoadingModels = false
    private(set) var hasConfiguredCredentials: Bool = false
    private(set) var credentialsRevision: Int = 0
    private(set) var providerCredentialsMap: [LCAgentProviderKind: Bool] = [:]
    private(set) var backgroundExecutionNote: String? = nil
    private(set) var hasCompletedInitialLoad: Bool = false

    var buildBridge: (any LCAgentBuildBridge)? = nil

    /// Cached Equatable summary updated only when status fields actually change so
    /// tab bar / status accessory observers avoid unnecessary SwiftUI invalidations.
    var statusSummary: LCAgentStatusSummary = .idle

    // MARK: - Internal Engine State (Non-Observed)

    @ObservationIgnored private var activeRunTask: Task<Void, Never>? = nil
    @ObservationIgnored private var activeRunProjectId: String? = nil
    @ObservationIgnored private var activeTurnUserMessageID: UUID? = nil
    @ObservationIgnored private var activeRunCheckpointID: UUID? = nil
    @ObservationIgnored private var activeRunEffectiveConfig: LCAgentProviderConfig? = nil
    @ObservationIgnored private var pendingRegenerationAnchorID: UUID? = nil
    @ObservationIgnored private var preIncognitoSessionId: UUID? = nil
    @ObservationIgnored private var activeReviewTask: Task<Void, Never>? = nil
    @ObservationIgnored private var reviewThreadID: UUID? = nil
    @ObservationIgnored private var pendingQuestionToolCall: LCAgentToolCall? = nil
    @ObservationIgnored private var pendingPartialToolResults: [LCAgentContentBlock] = []
    @ObservationIgnored private var pendingRemainingToolCalls: [LCAgentToolCall] = []
    @ObservationIgnored private var didAutoCheckpointThisRun = false
    @ObservationIgnored private var modelsFetchTask: Task<Void, Never>? = nil
    @ObservationIgnored private var modelsFetchGeneration: Int = 0
    @ObservationIgnored private var modelCatalogCache: [String: LCAgentCachedModelCatalogEntry] = [:]

    // Lazy startup hydration & off-main persistence coordination
    @ObservationIgnored private var hasStartedInitialLoad = false
    @ObservationIgnored private var initialLoadTask: Task<Void, Never>? = nil
    @ObservationIgnored private var reloadGeneration: Int = 0
    @ObservationIgnored private var sessionSwitchGeneration: Int = 0
    @ObservationIgnored private var credentialsRefreshGeneration: Int = 0
    @ObservationIgnored private var didMutateConfigBeforeLoad = false
    @ObservationIgnored private var didMutateSessionBeforeLoad = false
    @ObservationIgnored private var didMutateProjectBeforeLoad = false
    @ObservationIgnored private let persistenceActor = LCAgentDiskPersistenceActor()
    @ObservationIgnored private var backgroundObserverTask: Task<Void, Never>? = nil

    // Streaming delta coalescing (~60 ms)
    @ObservationIgnored private var pendingTextDelta = ""
    @ObservationIgnored private var pendingThinkingDelta = ""
    @ObservationIgnored private var lastLiveFlushUptime: UInt64 = 0
    @ObservationIgnored private var liveFlushTimerTask: Task<Void, Never>? = nil
    private static let liveStreamingCoalesceIntervalNs: UInt64 = 60_000_000

    #if os(iOS) && canImport(BackgroundTasks)
    @ObservationIgnored private var registeredBGTaskIdentifier: String? = nil
    @ObservationIgnored private var submittedBGTaskIdentifier: String? = nil
    @ObservationIgnored private var activeContinuedTask: BGContinuedProcessingTask? = nil
    @ObservationIgnored private var bgProgressTickerTask: Task<Void, Never>? = nil
    @ObservationIgnored private var lastPublishedBGSubtitle: String = ""
    #endif

    // MARK: - Storage Paths

    private static let modelCatalogFreshnessInterval: TimeInterval = 5 * 60

    nonisolated private static var agentDataRootURL: URL {
        LCPath.agentDataPath
    }

    nonisolated private static var configFileURL: URL {
        agentDataRootURL.appendingPathComponent("config.json")
    }

    nonisolated private static var modelCatalogCacheFileURL: URL {
        agentDataRootURL.appendingPathComponent("model-catalog-cache.json")
    }

    nonisolated private static var sessionsDirectoryURL: URL {
        agentDataRootURL.appendingPathComponent("sessions", isDirectory: true)
    }

    nonisolated private static var sessionsIndexFileURL: URL {
        sessionsDirectoryURL.appendingPathComponent("index.json")
    }

    // MARK: - Initialization (Zero-I/O Lazy Startup)

    private init() {
        let defaultConfig = LCAgentProviderConfig()
        self.config = defaultConfig
        self.availableModels = defaultConfig.activeProvider.fallbackModels
        self.isUsingFallbackModels = true
        self.modelFetchError = nil
        self.lastModelsFetchedAt = nil
        self.projects = []
        self.sessions = []
        self.currentThread = LCAgentSessionThread(projectId: nil)
        self.lastErrorKind = nil
        self.activeProjectId = nil
        self.hasConfiguredCredentials = false
        self.providerCredentialsMap = [:]
        refreshStatusSummary()
    }

    /// Idempotent off-main hydration of config, model catalog cache, projects,
    /// sessions, latest thread, and Keychain credential presence.
    func ensureLoaded() {
        guard !hasStartedInitialLoad else { return }
        hasStartedInitialLoad = true
        startBackgroundFlushObserverIfNeeded()

        let task = Task { @MainActor [weak self] in
            let snapshot = await Task.detached(priority: .userInitiated) {
                Self.loadInitialHydrationSnapshot()
            }.value
            guard let self else { return }
            self.applyInitialHydrationSnapshot(snapshot)
            self.hasCompletedInitialLoad = true
            self.initialLoadTask = nil
        }
        initialLoadTask = task
    }

    /// Ensures initial hydration has started and suspends until it finishes.
    func waitUntilLoaded() async {
        ensureLoaded()
        if let task = initialLoadTask {
            await task.value
        }
    }

    private func startBackgroundFlushObserverIfNeeded() {
        #if os(iOS) && canImport(UIKit)
        guard backgroundObserverTask == nil else { return }
        let persistence = persistenceActor
        backgroundObserverTask = Task { @MainActor [weak self] in
            let stream = NotificationCenter.default.notifications(named: UIApplication.didEnterBackgroundNotification)
            for await _ in stream {
                guard !Task.isCancelled else { break }
                if let self, !self.isIncognito, !self.currentThread.messages.isEmpty {
                    self.persistCurrentThread(saveEvenIfEmpty: false, immediate: true)
                }
                await persistence.flushNow()
            }
        }
        #endif
    }

    private nonisolated static func loadInitialHydrationSnapshot() -> LCAgentInitialHydrationSnapshot {
        let loadedConfig = loadConfigFromDisk()
        let loadedCatalogCache = loadModelCatalogCacheFromDisk()
        let loadedProjects = LCStudioProjectStore.listProjects()
        let loadedSummaries = loadSessionSummariesFromDisk()

        var latestThread: LCAgentSessionThread? = nil
        if let latestSummary = loadedSummaries.first,
           var loadedThread = loadThreadFromDisk(id: latestSummary.id) {
            if hasUnansweredToolCalls(in: loadedThread.messages) {
                loadedThread.wasInterrupted = true
            }
            latestThread = loadedThread
        }

        let (credMap, activeConfigured) = computeAllCredentialsSnapshot(for: loadedConfig)

        return LCAgentInitialHydrationSnapshot(
            config: loadedConfig,
            catalogCache: loadedCatalogCache,
            projects: loadedProjects,
            summaries: loadedSummaries,
            latestThread: latestThread,
            credentialsMap: credMap,
            activeCredentialsConfigured: activeConfigured
        )
    }

    private func applyInitialHydrationSnapshot(_ snapshot: LCAgentInitialHydrationSnapshot) {
        if !didMutateConfigBeforeLoad {
            self.config = snapshot.config
        }

        for (key, entry) in snapshot.catalogCache {
            if let existing = modelCatalogCache[key] {
                if entry.fetchedAt > existing.fetchedAt {
                    modelCatalogCache[key] = entry
                }
            } else {
                modelCatalogCache[key] = entry
            }
        }
        applyCachedOrFallbackModels(for: self.config)

        self.projects = snapshot.projects

        if !didMutateSessionBeforeLoad {
            self.sessions = snapshot.summaries
            if !isRunning && !isIncognito {
                if let loadedThread = snapshot.latestThread {
                    self.currentThread = loadedThread
                    self.lastErrorKind = loadedThread.lastError.map {
                        LCAgentError.classifyErrorKind(fromMessage: $0)
                    }
                    if !didMutateProjectBeforeLoad {
                        if let threadProjectId = loadedThread.projectId,
                           snapshot.projects.contains(where: { $0.id == threadProjectId }) {
                            self.activeProjectId = threadProjectId
                        } else {
                            self.activeProjectId = snapshot.projects.first?.id
                        }
                    }
                } else if !didMutateProjectBeforeLoad {
                    let initialProjectId = snapshot.projects.first?.id
                    self.currentThread.projectId = initialProjectId
                    self.activeProjectId = initialProjectId
                }
            }
        } else {
            // Merge loaded summaries with any newly created/updated session without clobbering currentThread.
            var merged = snapshot.summaries
            for existing in sessions where !merged.contains(where: { $0.id == existing.id }) {
                merged.append(existing)
            }
            merged.sort { $0.updatedAt > $1.updatedAt }
            self.sessions = merged

            if !didMutateProjectBeforeLoad {
                if let activeId = activeProjectId,
                   !snapshot.projects.contains(where: { $0.id == activeId }) {
                    self.activeProjectId = snapshot.projects.first?.id
                } else if activeProjectId == nil {
                    self.activeProjectId = snapshot.projects.first?.id
                }
            }
        }

        if didMutateConfigBeforeLoad {
            notifyCredentialsChanged()
        } else {
            if providerCredentialsMap != snapshot.credentialsMap {
                providerCredentialsMap = snapshot.credentialsMap
            }
            if hasConfiguredCredentials != snapshot.activeCredentialsConfigured {
                hasConfiguredCredentials = snapshot.activeCredentialsConfigured
            }
            credentialsRevision &+= 1
        }

        refreshStatusSummary()
    }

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

    private func applyCachedOrFallbackModels(for targetConfig: LCAgentProviderConfig) {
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

    nonisolated private static func computeAllCredentialsSnapshot(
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

    nonisolated private static func computeCredentialsConfigured(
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
            return LCAgentKeychain.hasAPIKey(for: .awsBedrock)
        case .azureOpenAI:
            return LCAgentKeychain.hasAPIKey(for: .azureOpenAI)
                && !config.azureEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .custom:
            switch config.customAuthMode {
            case .none:
                return true
            case .oauthPKCE:
                return LCAgentKeychain.hasOAuthToken(account: "custom")
            case .bearer, .xAPIKey, .customHeader:
                let trimmedBase = config.customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmedBase.isEmpty || LCAgentKeychain.hasAPIKey(for: .custom)
            case .awsSigV4:
                return LCAgentKeychain.hasAWSCredentials()
            }
        case .anthropic, .openAI, .gemini, .deepSeek, .openRouter, .xAI, .groq, .mistral:
            return LCAgentKeychain.hasAPIKey(for: provider)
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

    // MARK: - Session Management & Incognito Mode

    private var activeProjectInfo: LCStudioProjectInfo? {
        let targetId = isRunning ? (activeRunProjectId ?? activeProjectId) : activeProjectId
        guard let targetId, !targetId.isEmpty else { return nil }
        return projects.first(where: { $0.id == targetId }) ?? LCStudioProjectStore.loadProject(id: targetId)
    }

    private var activeProjectRootURL: URL? {
        let targetId = isRunning ? (activeRunProjectId ?? activeProjectId) : activeProjectId
        guard let targetId, !targetId.isEmpty else { return nil }
        return LCStudioProjectStore.projectDirectory(id: targetId)
    }

    func toggleIncognitoMode() {
        if isIncognito {
            exitIncognitoMode(restorePrevious: true)
            return
        }

        ensureLoaded()
        didMutateSessionBeforeLoad = true
        sessionSwitchGeneration &+= 1
        if isRunning {
            cancelRun()
        } else {
            finalizePendingRegenerationIfNeeded()
            resetTransientRunTrackingState()
        }
        cancelActiveReview()
        clearPendingQuestionsState()

        let previousThreadId = currentThread.id
        if !currentThread.messages.isEmpty {
            persistCurrentThread(saveEvenIfEmpty: false, immediate: true)
        }
        preIncognitoSessionId = previousThreadId

        reviewFindings = []
        queuedSteers = []
        backgroundExecutionNote = nil
        runStartedAt = nil
        currentTurnIndex = 0
        lastErrorKind = nil
        resetLiveStreamingBuffers()
        liveText = ""
        liveThinking = ""
        liveWritePreview = nil
        phaseText = "Ready"
        detailText = ""

        isIncognito = true
        currentThread = LCAgentSessionThread(title: "Incognito Chat", projectId: activeProjectId)
        refreshStatusSummary()
    }

    func exitIncognitoMode(restorePrevious: Bool = true) {
        guard isIncognito else { return }

        sessionSwitchGeneration &+= 1
        let generation = sessionSwitchGeneration
        if isRunning {
            cancelRun()
        } else {
            pendingRegenerationAnchorID = nil
            resetTransientRunTrackingState()
        }
        cancelActiveReview()
        clearPendingQuestionsState()

        // Wipe ephemeral incognito messages from memory immediately.
        currentThread.messages = []
        currentThread.fileChanges = []
        currentThread.turnVariantGroups = [:]
        currentThread.lastError = nil

        reviewFindings = []
        queuedSteers = []
        backgroundExecutionNote = nil
        runStartedAt = nil
        currentTurnIndex = 0
        lastErrorKind = nil
        resetLiveStreamingBuffers()
        liveText = ""
        liveThinking = ""
        liveWritePreview = nil
        phaseText = "Ready"
        detailText = ""

        isIncognito = false
        let savedPreviousId = preIncognitoSessionId
        preIncognitoSessionId = nil

        guard restorePrevious else {
            currentThread = LCAgentSessionThread(projectId: activeProjectId)
            refreshStatusSummary()
            return
        }

        let targetIdToRestore: UUID? = {
            if let savedPreviousId, sessions.contains(where: { $0.id == savedPreviousId }) {
                return savedPreviousId
            }
            return sessions.first?.id
        }()

        // Immediately replace the wiped incognito thread with a clean normal thread
        // while the restored session loads asynchronously from disk.
        currentThread = LCAgentSessionThread(projectId: activeProjectId)
        refreshStatusSummary()

        guard let targetId = targetIdToRestore else { return }
        let persistence = persistenceActor
        Task { @MainActor [weak self] in
            let loaded = await persistence.loadThread(id: targetId)
            guard let self,
                  self.sessionSwitchGeneration == generation,
                  !self.isRunning,
                  !self.isIncognito else {
                return
            }
            if var thread = loaded {
                if Self.hasUnansweredToolCalls(in: thread.messages) {
                    thread.wasInterrupted = true
                }
                self.currentThread = thread
                self.lastErrorKind = thread.lastError.map { LCAgentError.classifyErrorKind(fromMessage: $0) }
                if let pid = thread.projectId, self.projects.contains(where: { $0.id == pid }) {
                    self.activeProjectId = pid
                }
                self.phaseText = thread.wasInterrupted ? "Interrupted" : "Ready"
                self.detailText = thread.lastError ?? ""
            } else {
                self.currentThread = LCAgentSessionThread(projectId: self.activeProjectId)
                self.lastErrorKind = nil
                self.phaseText = "Ready"
                self.detailText = ""
            }
            self.refreshStatusSummary()
        }
    }

    func compactCurrentSessionNow() async -> String {
        await waitUntilLoaded()
        if isRunning {
            return "Cannot compact while the agent is actively running. Stop the current run or wait for it to finish first."
        }

        let originalMessages = currentThread.messages
        let beforeCount = originalMessages.count
        if beforeCount < 4 {
            return "Session is already short (\(beforeCount) messages) — nothing to compact."
        }

        let beforeTokens = Self.estimateTokenCount(originalMessages)
        let compacted = await Task.detached(priority: .userInitiated) {
            Self.forceCompactMessagesForManualCommand(originalMessages, initialTokens: beforeTokens)
        }.value

        guard !isRunning else {
            return "Skipped compaction because an agent run started."
        }

        let afterCount = compacted.count
        let afterTokens = Self.estimateTokenCount(compacted)
        let freedTokens = max(0, beforeTokens - afterTokens)

        if afterCount == beforeCount && freedTokens == 0 {
            return "Session context is already compact (\(beforeCount) messages, ~\(Self.formatCompactNumber(beforeTokens)) tokens)."
        }

        currentThread.messages = compacted
        currentThread.updatedAt = Date()
        recalculateThreadTokenTotals()
        if !isIncognito {
            persistCurrentThread(saveEvenIfEmpty: true, immediate: true)
        }
        refreshStatusSummary()

        return "Compacted context: \(beforeCount) → \(afterCount) messages (~\(Self.formatCompactNumber(freedTokens)) tokens freed)."
    }

    private nonisolated static func forceCompactMessagesForManualCommand(
        _ messages: [LCAgentMessage],
        initialTokens: Int
    ) -> [LCAgentMessage] {
        // First pass: invoke LCAgentContextCompactor with a tight budget (~30% of current tokens)
        // so both Stage 1 tool-output pruning and Stage 2 <session_handoff> synthesis trigger cleanly.
        let tightWindow = max(1_024, min(max(1_024, initialTokens / 3), 12_000))
        let stageCompacted = LCAgentContextCompactor.compactMessagesForAPI(
            messages,
            contextWindow: tightWindow,
            reservedOverheadTokens: 0
        )
        if stageCompacted.count < messages.count {
            return stageCompacted
        }

        // Fallback for short-token conversations that still have >= 4 messages:
        // preserve atomic assistant(toolUse) + toolResult pairs, keep the initial goal group +
        // synthesized <session_handoff> + most recent turns.
        let groups = groupAtomicTurnsForManualCompact(stageCompacted)
        guard groups.count > 2 else {
            return stageCompacted
        }

        let keepTailCount = groups.count >= 4 ? 2 : 1
        let dropEndIndex = groups.count - keepTailCount
        guard dropEndIndex > 1 else {
            return stageCompacted
        }

        let firstGroup = groups[0]
        let middleGroups = Array(groups[1..<dropEndIndex])
        let tailGroups = Array(groups[dropEndIndex...])
        let handoff = LCAgentContextCompactor.buildSessionHandoff(
            from: middleGroups,
            droppedGroupCount: middleGroups.count
        )

        var result = firstGroup
        result.append(LCAgentMessage(role: .user, blocks: [.text(handoff)]))
        for group in tailGroups {
            result.append(contentsOf: group)
        }
        return result
    }

    private nonisolated static func groupAtomicTurnsForManualCompact(
        _ messages: [LCAgentMessage]
    ) -> [[LCAgentMessage]] {
        var groups: [[LCAgentMessage]] = []
        var idx = 0
        while idx < messages.count {
            let msg = messages[idx]
            let hasToolUse = msg.blocks.contains {
                if case .toolUse = $0 { return true }
                return false
            }
            if msg.role == .assistant && hasToolUse {
                var group: [LCAgentMessage] = [msg]
                var nextIdx = idx + 1
                while nextIdx < messages.count {
                    let nextMsg = messages[nextIdx]
                    let isToolTurn = nextMsg.role == .tool || (nextMsg.role == .user && nextMsg.blocks.contains {
                        if case .toolResult = $0 { return true }
                        return false
                    })
                    if isToolTurn {
                        group.append(nextMsg)
                        nextIdx += 1
                    } else {
                        break
                    }
                }
                groups.append(group)
                idx = nextIdx
            } else {
                groups.append([msg])
                idx += 1
            }
        }
        return groups
    }

    private nonisolated static func formatCompactNumber(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    func createNewSession(projectId: String? = nil) {
        ensureLoaded()
        didMutateSessionBeforeLoad = true
        if projectId != nil {
            didMutateProjectBeforeLoad = true
        }
        sessionSwitchGeneration &+= 1
        if isRunning {
            cancelRun()
        } else if pendingRegenerationAnchorID != nil {
            finalizePendingRegenerationIfNeeded()
            resetTransientRunTrackingState()
            if !isIncognito && !currentThread.messages.isEmpty {
                persistCurrentThread(saveEvenIfEmpty: false, immediate: true)
            }
        } else {
            resetTransientRunTrackingState()
        }
        cancelActiveReview()
        clearPendingQuestionsState()
        reviewFindings = []
        queuedSteers = []
        backgroundExecutionNote = nil
        runStartedAt = nil
        currentTurnIndex = 0
        lastErrorKind = nil

        let targetProjectId = projectId ?? activeProjectId
        if isIncognito {
            currentThread = LCAgentSessionThread(title: "Incognito Chat", projectId: targetProjectId)
        } else {
            currentThread = LCAgentSessionThread(projectId: targetProjectId)
        }
        if let targetProjectId {
            activeProjectId = targetProjectId
        }
        phaseText = "Ready"
        detailText = ""
        resetLiveStreamingBuffers()
        liveText = ""
        liveThinking = ""
        liveWritePreview = nil
        if !isIncognito {
            persistCurrentThread(saveEvenIfEmpty: false)
        }
        refreshStatusSummary()
    }

    func switchSession(id: UUID) {
        ensureLoaded()
        didMutateSessionBeforeLoad = true
        if isIncognito {
            if isRunning {
                cancelRun()
            } else {
                pendingRegenerationAnchorID = nil
                resetTransientRunTrackingState()
            }
            currentThread.messages = []
            currentThread.fileChanges = []
            currentThread.turnVariantGroups = [:]
            isIncognito = false
            preIncognitoSessionId = nil
        }
        guard id != currentThread.id else { return }
        if isRunning {
            cancelRun()
        } else if pendingRegenerationAnchorID != nil {
            finalizePendingRegenerationIfNeeded()
            resetTransientRunTrackingState()
            if !currentThread.messages.isEmpty {
                persistCurrentThread(saveEvenIfEmpty: false, immediate: true)
            }
        } else {
            resetTransientRunTrackingState()
        }
        cancelActiveReview()
        clearPendingQuestionsState()
        reviewFindings = []
        queuedSteers = []
        backgroundExecutionNote = nil
        runStartedAt = nil
        currentTurnIndex = 0

        sessionSwitchGeneration &+= 1
        let generation = sessionSwitchGeneration
        let persistence = persistenceActor
        Task { @MainActor [weak self] in
            guard let loaded = await persistence.loadThread(id: id) else { return }
            guard let self, self.sessionSwitchGeneration == generation, !self.isRunning else { return }
            var thread = loaded
            if Self.hasUnansweredToolCalls(in: thread.messages) {
                thread.wasInterrupted = true
            }
            self.currentThread = thread
            self.lastErrorKind = thread.lastError.map { LCAgentError.classifyErrorKind(fromMessage: $0) }
            if let pid = thread.projectId, self.projects.contains(where: { $0.id == pid }) {
                self.activeProjectId = pid
            }
            self.phaseText = thread.wasInterrupted ? "Interrupted" : "Ready"
            self.detailText = thread.lastError ?? ""
            self.resetLiveStreamingBuffers()
            self.liveText = ""
            self.liveThinking = ""
            self.liveWritePreview = nil
            self.refreshStatusSummary()
        }
    }

    func deleteSession(id: UUID) {
        ensureLoaded()
        didMutateSessionBeforeLoad = true
        if id == currentThread.id {
            if isRunning {
                cancelRun()
            } else {
                pendingRegenerationAnchorID = nil
                resetTransientRunTrackingState()
            }
        }
        if id == currentThread.id || id == reviewThreadID {
            cancelActiveReview()
        }

        sessions.removeAll { $0.id == id }
        let updatedSummaries = sessions
        let persistence = persistenceActor
        Task {
            await persistence.deleteThreadFile(id: id)
            await persistence.saveSummaries(updatedSummaries)
        }

        if id == currentThread.id {
            sessionSwitchGeneration &+= 1
            let generation = sessionSwitchGeneration
            clearPendingQuestionsState()
            reviewFindings = []
            queuedSteers = []
            runStartedAt = nil
            currentTurnIndex = 0
            resetLiveStreamingBuffers()
            liveText = ""
            liveThinking = ""
            liveWritePreview = nil

            if let nextSummary = sessions.first {
                let nextID = nextSummary.id
                Task { @MainActor [weak self] in
                    let loaded = await persistence.loadThread(id: nextID)
                    guard let self, self.sessionSwitchGeneration == generation, !self.isRunning else { return }
                    if var nextThread = loaded {
                        if Self.hasUnansweredToolCalls(in: nextThread.messages) {
                            nextThread.wasInterrupted = true
                        }
                        self.currentThread = nextThread
                        self.lastErrorKind = nextThread.lastError.map { LCAgentError.classifyErrorKind(fromMessage: $0) }
                        if let pid = nextThread.projectId, self.projects.contains(where: { $0.id == pid }) {
                            self.activeProjectId = pid
                        }
                        self.phaseText = nextThread.wasInterrupted ? "Interrupted" : "Ready"
                        self.detailText = nextThread.lastError ?? ""
                    } else {
                        self.currentThread = LCAgentSessionThread(projectId: self.activeProjectId)
                        self.lastErrorKind = nil
                        self.phaseText = "Ready"
                        self.detailText = ""
                    }
                    self.refreshStatusSummary()
                }
            } else {
                currentThread = LCAgentSessionThread(projectId: activeProjectId)
                lastErrorKind = nil
                phaseText = "Ready"
                detailText = ""
            }
        }

        refreshStatusSummary()
    }

    func renameSession(id: UUID, title: String) {
        ensureLoaded()
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if id == currentThread.id {
            currentThread.title = trimmed
            currentThread.updatedAt = Date()
            let shouldSave = !currentThread.messages.isEmpty || sessions.contains(where: { $0.id == id })
            persistCurrentThread(saveEvenIfEmpty: shouldSave, immediate: true)
            refreshStatusSummary()
            return
        }

        let now = Date()
        if let idx = sessions.firstIndex(where: { $0.id == id }) {
            var updated = sessions
            updated[idx].title = trimmed
            updated[idx].updatedAt = now
            updated.sort { $0.updatedAt > $1.updatedAt }
            sessions = updated
        }
        let persistence = persistenceActor
        Task { @MainActor [weak self] in
            let renamedSummary = await persistence.renameStoredSession(id: id, title: trimmed, updatedAt: now)
            guard let self else { return }
            if let summary = renamedSummary {
                var updated = self.sessions
                updated.removeAll { $0.id == id }
                updated.insert(summary, at: 0)
                updated.sort { $0.updatedAt > $1.updatedAt }
                self.sessions = updated
            }
            await persistence.saveSummaries(self.sessions)
            self.refreshStatusSummary()
        }

        refreshStatusSummary()
    }

    // MARK: - Project Management

    func selectProject(id: String?) {
        ensureLoaded()
        didMutateProjectBeforeLoad = true
        activeProjectId = id
        if !isRunning {
            currentThread.projectId = id
            if !currentThread.messages.isEmpty {
                persistCurrentThread(saveEvenIfEmpty: false)
            }
        }
        refreshStatusSummary()
    }

    @discardableResult
    func createProject(
        name: String,
        template: String = "swiftui",
        bundleIdentifier: String? = nil
    ) throws -> LCStudioProjectInfo {
        let project = try LCStudioProjectStore.createProject(
            name: name,
            bundleIdentifier: bundleIdentifier,
            template: template
        )
        projects = LCStudioProjectStore.listProjects()
        selectProject(id: project.id)
        return project
    }

    func deleteProject(id: String) throws {
        if isRunning && activeRunProjectId == id {
            throw LCStudioProjectStoreError.ioFailed(
                "Cannot delete project '\(id)' while an Agent run is actively using it. Stop the Agent first."
            )
        }
        try LCStudioProjectStore.deleteProject(id: id)
        projects = LCStudioProjectStore.listProjects()
        if activeProjectId == id {
            let fallback = projects.first?.id
            selectProject(id: fallback)
        }
    }

    // MARK: - Prompting, Mid-Run Steering & Structured Questions

    func sendUserMessage(
        _ rawPrompt: String,
        contextAttachments: [String] = [],
        imageAttachments: [LCAgentImageAttachment] = [],
        attachedMentions: [LCAgentContextMention] = [],
        invokedSkillName: String? = nil
    ) {
        sendPrompt(
            rawPrompt,
            contextAttachments: contextAttachments,
            imageAttachments: imageAttachments,
            attachedMentions: attachedMentions,
            invokedSkillName: invokedSkillName
        )
    }

    func sendPrompt(
        _ rawPrompt: String,
        contextAttachments: [String] = [],
        imageAttachments: [LCAgentImageAttachment] = [],
        attachedMentions: [LCAgentContextMention] = [],
        invokedSkillName: String? = nil
    ) {
        if !hasCompletedInitialLoad {
            ensureLoaded()
            if let loadTask = initialLoadTask {
                Task { @MainActor [weak self] in
                    await loadTask.value
                    self?.sendPrompt(
                        rawPrompt,
                        contextAttachments: contextAttachments,
                        imageAttachments: imageAttachments,
                        attachedMentions: attachedMentions,
                        invokedSkillName: invokedSkillName
                    )
                }
                return
            }
        }

        if !attachedMentions.isEmpty {
            let activeProject = activeProjectInfo
            let expectedThreadID = currentThread.id
            let expectedIncognito = isIncognito
            Task { @MainActor [weak self] in
                let resolvedBlock = await LCAgentSlashMentionEngine.resolveMentionsBlock(
                    attachedMentions,
                    activeProject: activeProject
                )
                guard let self,
                      self.currentThread.id == expectedThreadID,
                      self.isIncognito == expectedIncognito else {
                    return
                }
                var seenMentionIds: Set<String> = []
                let mentionChips = attachedMentions.compactMap { mention -> String? in
                    guard seenMentionIds.insert(mention.id).inserted else { return nil }
                    return mention.chipTitle
                }
                let preResolvedBlocks = resolvedBlock.map { [$0] } ?? []
                self.submitResolvedPrompt(
                    rawPrompt,
                    contextAttachments: contextAttachments,
                    imageAttachments: imageAttachments,
                    preResolvedContextBlocks: preResolvedBlocks,
                    preResolvedLabels: mentionChips,
                    invokedSkillName: invokedSkillName
                )
            }
            return
        }

        submitResolvedPrompt(
            rawPrompt,
            contextAttachments: contextAttachments,
            imageAttachments: imageAttachments,
            preResolvedContextBlocks: [],
            preResolvedLabels: [],
            invokedSkillName: invokedSkillName
        )
    }

    private func submitResolvedPrompt(
        _ rawPrompt: String,
        contextAttachments: [String],
        imageAttachments: [LCAgentImageAttachment],
        preResolvedContextBlocks: [String],
        preResolvedLabels: [String],
        invokedSkillName: String?
    ) {
        let trimmed = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedManualAttachments = contextAttachments
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let validImages = imageAttachments.filter {
            !$0.dataBase64.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        var allAttachmentBlocks = cleanedManualAttachments
        var allLabels = cleanedManualAttachments.map { Self.extractContextLabel(from: $0) }

        if !preResolvedContextBlocks.isEmpty {
            allAttachmentBlocks.append(contentsOf: preResolvedContextBlocks)
        }
        if !preResolvedLabels.isEmpty {
            allLabels.append(contentsOf: preResolvedLabels)
        }

        var activatedSkillDisplayName: String? = nil
        if let rawSkill = invokedSkillName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawSkill.isEmpty {
            let normalizedSkill = rawSkill.hasPrefix("/") ? String(rawSkill.dropFirst()) : rawSkill
            if let loaded = try? LCAgentSkillManager.shared.loadSkillInstructions(
                name: normalizedSkill,
                projectRoot: activeProjectRootURL
            ) {
                var skillLines: [String] = [
                    "<active_skill name=\"\(loaded.metadata.name)\" scope=\"\(loaded.metadata.scope.rawValue)\">"
                ]
                if !loaded.resourcePaths.isEmpty {
                    let preview = loaded.resourcePaths.prefix(20).joined(separator: ", ")
                    let moreSuffix = loaded.resourcePaths.count > 20 ? " (+\(loaded.resourcePaths.count - 20) more)" : ""
                    skillLines.append("Resources (use skills_manage action='read_resource' if needed): \(preview)\(moreSuffix)")
                }
                if !loaded.body.isEmpty {
                    skillLines.append(loaded.body)
                }
                skillLines.append("</active_skill>")
                allAttachmentBlocks.append(skillLines.joined(separator: "\n"))
                allLabels.append("/\(loaded.metadata.name)")
                activatedSkillDisplayName = loaded.metadata.name
            }
        }

        guard !trimmed.isEmpty || !allAttachmentBlocks.isEmpty || !validImages.isEmpty else { return }

        let effectiveUserText: String
        if !trimmed.isEmpty {
            effectiveUserText = trimmed
        } else if let skillName = activatedSkillDisplayName {
            effectiveUserText = "Apply /\(skillName)."
        } else if !validImages.isEmpty {
            effectiveUserText = "Inspect the attached screenshot."
        } else if !preResolvedLabels.isEmpty {
            effectiveUserText = "Inspect the attached context."
        } else {
            effectiveUserText = ""
        }

        let composedText: String
        if allAttachmentBlocks.isEmpty {
            composedText = effectiveUserText
        } else {
            let attachmentSection = allAttachmentBlocks.joined(separator: "\n\n---\n\n")
            composedText = effectiveUserText.isEmpty
                ? "<attached_context>\n\(attachmentSection)\n</attached_context>"
                : "\(effectiveUserText)\n\n<attached_context>\n\(attachmentSection)\n</attached_context>"
        }

        let contextLabels: [String]? = allLabels.isEmpty ? nil : allLabels

        // Mid-run steering: queue user messages (including attached images) to be injected before the next turn.
        if isRunning {
            if validImages.isEmpty, allAttachmentBlocks.isEmpty, LCAgentLocalCommand(utterance: trimmed) == .stop {
                cancelRun()
                detailText = "Stopped."
                refreshStatusSummary()
                return
            }
            queuedSteers.append(
                LCAgentQueuedSteer(
                    text: composedText,
                    imageAttachments: validImages
                )
            )
            detailText = "\(queuedSteers.count) queued update\(queuedSteers.count == 1 ? "" : "s")"
            refreshStatusSummary()
            return
        }

        // If the user sends a normal prompt while questions are pending, close out
        // the pending ask_user tool call with their free-text reply (and preserve any attached images).
        if !pendingQuestions.isEmpty, let questionCall = pendingQuestionToolCall {
            let answerText: String
            if validImages.isEmpty {
                answerText = composedText
            } else {
                answerText = "\(composedText)\n[\(validImages.count) image attachment\(validImages.count == 1 ? "" : "s") provided in follow-up user message]"
            }
            let fallbackAnswers: [String: String] = Dictionary(
                uniqueKeysWithValues: pendingQuestions.map { ($0.id, answerText) }
            )
            submitQuestionAnswers(
                fallbackAnswers,
                questionCallOverride: questionCall,
                attachedImages: validImages
            )
            return
        }

        // Repair any orphaned tool calls from an earlier crash/interruption before appending.
        repairUnansweredToolCallsIfNeeded(
            reason: "Previous run ended before tool execution completed."
        )

        if !isIncognito && (currentThread.messages.isEmpty || currentThread.title == "New Session") {
            let titleSource = !effectiveUserText.isEmpty
                ? effectiveUserText
                : (contextLabels?.first ?? composedText)
            currentThread.title = Self.deriveSessionTitle(from: titleSource)
        }
        currentThread.projectId = activeProjectId
        currentThread.lastError = nil
        currentThread.wasInterrupted = false
        lastErrorKind = nil
        currentThread.updatedAt = Date()

        var messageBlocks: [LCAgentContentBlock] = [.text(composedText)]
        for image in validImages {
            messageBlocks.append(
                .image(
                    dataBase64: image.dataBase64,
                    mimeType: image.mimeType,
                    caption: image.caption
                )
            )
        }

        currentThread.messages.append(
            LCAgentMessage(
                role: .user,
                blocks: messageBlocks,
                attachedContextLabels: contextLabels
            )
        )
        persistCurrentThread(saveEvenIfEmpty: true)

        startAgentLoop()
    }

    func removeQueuedSteer(id: UUID) {
        queuedSteers.removeAll { $0.id == id }
        updateQueuedSteerDetailTextIfNeeded()
        refreshStatusSummary()
    }

    func removeQueuedSteer(at index: Int) {
        guard queuedSteers.indices.contains(index) else { return }
        queuedSteers.remove(at: index)
        updateQueuedSteerDetailTextIfNeeded()
        refreshStatusSummary()
    }

    private func updateQueuedSteerDetailTextIfNeeded() {
        guard isRunning else { return }
        let showingQueueDetail = detailText.hasSuffix("queued update") || detailText.hasSuffix("queued updates")
        guard showingQueueDetail else { return }
        if queuedSteers.isEmpty {
            detailText = (activeRunEffectiveConfig ?? config).selectedModelID
        } else {
            detailText = "\(queuedSteers.count) queued update\(queuedSteers.count == 1 ? "" : "s")"
        }
    }

    func submitQuestionAnswers(_ answers: [String: String]) {
        guard let questionCall = pendingQuestionToolCall else {
            clearPendingQuestionsState()
            refreshStatusSummary()
            return
        }
        submitQuestionAnswers(answers, questionCallOverride: questionCall)
    }

    private func submitQuestionAnswers(
        _ answers: [String: String],
        questionCallOverride questionCall: LCAgentToolCall,
        attachedImages: [LCAgentImageAttachment] = []
    ) {
        let questionsSnapshot = pendingQuestions
        let priorResults = pendingPartialToolResults
        let remainingCalls = pendingRemainingToolCalls

        clearPendingQuestionsState()

        var formattedLines: [String] = ["User answers:"]
        for question in questionsSnapshot {
            let answer = answers[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? answers[question.prompt]?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? "(no answer provided)"
            formattedLines.append("- [\(question.id)] \(question.prompt)\n  Answer: \(answer)")
        }

        let answerPayload = LCAgentToolResultPayload(
            toolUseId: questionCall.id,
            name: questionCall.name,
            content: formattedLines.joined(separator: "\n"),
            isError: false
        )

        var collectedResults = priorResults
        collectedResults.append(.toolResult(answerPayload))

        startAgentLoop(
            initialToolResults: collectedResults,
            pendingCallsToFinish: remainingCalls,
            followUpImages: attachedImages
        )
    }

    func cancelRun() {
        activeRunTask?.cancel()
        activeRunTask = nil
        activeRunProjectId = nil
        queuedSteers = []

        let hadPendingQuestion = pendingQuestionToolCall != nil
        let partialResults = pendingPartialToolResults
        clearPendingQuestionsState()

        // Flush any already-completed tool results from the interrupted batch alongside
        // synthetic cancellation results for remaining unanswered tool calls so completed
        // work is preserved and the thread stays strictly valid for all providers.
        flushPartialAndRepairUnansweredToolCalls(
            partialResults: partialResults,
            reason: "Stopped by user."
        )

        finalizePendingRegenerationIfNeeded()
        resetTransientRunTrackingState()

        isRunning = false
        runStartedAt = nil
        currentTurnIndex = 0
        currentThread.wasInterrupted = false
        resetLiveStreamingBuffers()
        liveText = ""
        liveThinking = ""
        liveWritePreview = nil
        phaseText = hadPendingQuestion ? "Cancelled" : "Stopped"
        detailText = ""

        if !currentThread.messages.isEmpty {
            currentThread.updatedAt = Date()
            persistCurrentThread(saveEvenIfEmpty: false, immediate: true)
        }

        finishContinuedProcessingTask(success: false)
        refreshStatusSummary()
    }

    func dismissLastError() {
        currentThread.lastError = nil
        currentThread.wasInterrupted = false
        lastErrorKind = nil
        if !isRunning && (phaseText == "Error" || phaseText == "Interrupted") {
            phaseText = pendingQuestions.isEmpty ? "Ready" : "Waiting for your answer"
        }
        detailText = ""
        persistCurrentThread(saveEvenIfEmpty: false)
        refreshStatusSummary()
    }

    func retryLastFailedTurn() {
        guard !isRunning else { return }
        guard !currentThread.messages.isEmpty else { return }

        let partialResults = pendingPartialToolResults
        clearPendingQuestionsState()
        currentThread.lastError = nil
        currentThread.wasInterrupted = false
        lastErrorKind = nil

        flushPartialAndRepairUnansweredToolCalls(
            partialResults: partialResults,
            reason: "Previous attempt failed before tool execution completed."
        )

        // Ensure Anthropic / Bedrock / Gemini never receive an invalid trailing .assistant message.
        if let lastMessage = currentThread.messages.last, lastMessage.role == .assistant {
            let hasCompletedText = !lastMessage.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasToolUse = lastMessage.blocks.contains {
                if case .toolUse = $0 { return true }
                return false
            }
            if hasCompletedText && !hasToolUse {
                currentThread.messages.append(
                    LCAgentMessage(
                        role: .user,
                        blocks: [.text("The previous attempt encountered an error before finishing. Please continue from where you left off.")]
                    )
                )
            } else {
                currentThread.messages.removeLast()
                recalculateThreadTokenTotals()
                if currentThread.messages.last?.role == .assistant {
                    currentThread.messages.append(
                        LCAgentMessage(
                            role: .user,
                            blocks: [.text("Please continue from where you left off.")]
                        )
                    )
                }
            }
        }

        guard !currentThread.messages.isEmpty else {
            persistCurrentThread(saveEvenIfEmpty: false)
            refreshStatusSummary()
            return
        }

        // If retrying immediately after a failed/cancelled regeneration that produced zero messages,
        // replace that empty variant slot cleanly instead of accumulating an empty branch.
        if let lastUser = currentThread.messages.last,
           lastUser.role == .user,
           var group = currentThread.turnVariantGroups[lastUser.id],
           group.variants.indices.contains(group.activeIndex),
           group.variants[group.activeIndex].messages.isEmpty,
           group.variants.count > 1 {
            group.variants.remove(at: group.activeIndex)
            group.activeIndex = max(0, min(group.activeIndex, group.variants.count - 1))
            currentThread.turnVariantGroups[lastUser.id] = group
            pendingRegenerationAnchorID = lastUser.id
            activeTurnUserMessageID = lastUser.id
        }

        currentThread.updatedAt = Date()
        persistCurrentThread(saveEvenIfEmpty: false)
        startAgentLoop()
    }

    func resumeInterruptedRun() {
        guard !isRunning else { return }
        guard !currentThread.messages.isEmpty else { return }

        currentThread.lastError = nil
        currentThread.wasInterrupted = false
        lastErrorKind = nil

        let repaired = repairUnansweredToolCallsIfNeeded(
            reason: "Previous run was interrupted before tool execution completed. Please continue where you left off."
        )

        if !repaired, currentThread.messages.last?.role == .assistant {
            currentThread.messages.append(
                LCAgentMessage(
                    role: .user,
                    blocks: [.text("The previous run was interrupted. Please review the current workspace state and continue where you left off.")]
                )
            )
        }

        currentThread.updatedAt = Date()
        persistCurrentThread(saveEvenIfEmpty: false)
        startAgentLoop()
    }

    // MARK: - Turn Management Actions

    var uniqueEditedFileCount: Int {
        Set(currentThread.fileChanges.map(\.filePath)).count
    }

    func fileChanges(forTurnUserMessageID anchorUserMessageID: UUID) -> [LCAgentFileChangeSummary] {
        currentThread.fileChanges.filter { $0.turnUserMessageID == anchorUserMessageID }
    }

    func turnVariantInfo(forUserMessageID anchorUserMessageID: UUID) -> (activeIndex: Int, count: Int)? {
        guard let group = currentThread.turnVariantGroups[anchorUserMessageID],
              group.variants.count > 1 else {
            return nil
        }
        let clampedIndex = min(max(0, group.activeIndex), group.variants.count - 1)
        return (activeIndex: clampedIndex, count: group.variants.count)
    }

    func regenerateLastAssistantTurn() {
        regenerateTurn(forUserMessageID: nil, overrideModelID: nil)
    }

    func regenerateTurn(forUserMessageID anchorUserMessageID: UUID? = nil, overrideModelID: String? = nil) {
        guard !isRunning else { return }

        let resolvedAnchorIdx: Int?
        if let anchorUserMessageID {
            resolvedAnchorIdx = currentThread.messages.firstIndex(where: {
                $0.id == anchorUserMessageID && $0.role == .user
            })
        } else {
            resolvedAnchorIdx = currentThread.messages.lastIndex(where: { $0.role == .user })
        }
        guard let anchorIdx = resolvedAnchorIdx else { return }
        let anchorID = currentThread.messages[anchorIdx].id

        clearPendingQuestionsState()

        let sliceStart = currentThread.messages.index(after: anchorIdx)
        var sliceEnd = sliceStart
        while sliceEnd < currentThread.messages.count && currentThread.messages[sliceEnd].role != .user {
            sliceEnd += 1
        }
        let existingSlice = Array(currentThread.messages[sliceStart..<sliceEnd])
        let trailingMessages: [LCAgentMessage]? = sliceEnd < currentThread.messages.count
            ? Array(currentThread.messages[sliceEnd...])
            : nil

        var affectedUserIDs: Set<UUID> = [anchorID]
        if let trailingMessages {
            for msg in trailingMessages where msg.role == .user {
                affectedUserIDs.insert(msg.id)
            }
        }
        let existingFileChanges = currentThread.fileChanges.filter { fc in
            fc.turnUserMessageID.map { affectedUserIDs.contains($0) } ?? false
        }

        let existingModelID = existingSlice.last(where: { $0.role == .assistant && $0.modelID != nil })?.modelID
        let existingProvider = existingSlice.last(where: { $0.role == .assistant && $0.provider != nil })?.provider
        let existingCreatedAt = existingSlice.first?.createdAt ?? Date()

        if var group = currentThread.turnVariantGroups[anchorID] {
            if group.variants.indices.contains(group.activeIndex) {
                if existingSlice.isEmpty
                    && group.variants[group.activeIndex].messages.isEmpty
                    && group.variants.count > 1 {
                    group.variants.remove(at: group.activeIndex)
                    group.activeIndex = max(0, min(group.activeIndex, group.variants.count - 1))
                } else {
                    var updated = group.variants[group.activeIndex]
                    updated.messages = existingSlice
                    updated.fileChanges = existingFileChanges
                    updated.trailingMessages = trailingMessages
                    if updated.modelID == nil {
                        updated.modelID = existingModelID
                    }
                    if updated.provider == nil {
                        updated.provider = existingProvider
                    }
                    group.variants[group.activeIndex] = updated
                }
            } else if !existingSlice.isEmpty {
                group.variants.append(
                    LCAgentTurnVariant(
                        messages: existingSlice,
                        fileChanges: existingFileChanges,
                        trailingMessages: trailingMessages,
                        modelID: existingModelID,
                        provider: existingProvider,
                        createdAt: existingCreatedAt
                    )
                )
                group.activeIndex = group.variants.count - 1
            }
            currentThread.turnVariantGroups[anchorID] = group
        } else if !existingSlice.isEmpty {
            let initialVariant = LCAgentTurnVariant(
                messages: existingSlice,
                fileChanges: existingFileChanges,
                trailingMessages: trailingMessages,
                modelID: existingModelID,
                provider: existingProvider,
                createdAt: existingCreatedAt
            )
            currentThread.turnVariantGroups[anchorID] = LCAgentTurnVariantGroup(
                anchorUserMessageID: anchorID,
                variants: [initialVariant],
                activeIndex: 0
            )
        }

        if sliceStart < currentThread.messages.endIndex {
            currentThread.messages.removeSubrange(sliceStart...)
        }
        currentThread.fileChanges.removeAll { fc in
            fc.turnUserMessageID.map { affectedUserIDs.contains($0) } ?? false
        }

        repairUnansweredToolCallsIfNeeded(
            reason: "Previous attempt ended before tool execution completed."
        )
        recalculateThreadTokenTotals()

        pendingRegenerationAnchorID = anchorID
        activeTurnUserMessageID = anchorID

        currentThread.lastError = nil
        currentThread.wasInterrupted = false
        lastErrorKind = nil
        currentThread.updatedAt = Date()
        persistCurrentThread(saveEvenIfEmpty: false)
        startAgentLoop(overrideModelID: overrideModelID)
    }

    func selectTurnVariant(forUserMessageID anchorUserMessageID: UUID, index: Int) {
        guard !isRunning else { return }
        guard var group = currentThread.turnVariantGroups[anchorUserMessageID],
              group.variants.indices.contains(index),
              index != group.activeIndex else {
            return
        }
        guard let anchorIdx = currentThread.messages.firstIndex(where: {
            $0.id == anchorUserMessageID && $0.role == .user
        }) else {
            return
        }

        clearPendingQuestionsState()

        let sliceStart = currentThread.messages.index(after: anchorIdx)
        var sliceEnd = sliceStart
        while sliceEnd < currentThread.messages.count && currentThread.messages[sliceEnd].role != .user {
            sliceEnd += 1
        }
        let currentSlice = Array(currentThread.messages[sliceStart..<sliceEnd])
        let currentTrailing: [LCAgentMessage]? = sliceEnd < currentThread.messages.count
            ? Array(currentThread.messages[sliceEnd...])
            : nil

        var outgoingUserIDs: Set<UUID> = [anchorUserMessageID]
        if let currentTrailing {
            for msg in currentTrailing where msg.role == .user {
                outgoingUserIDs.insert(msg.id)
            }
        }
        let outgoingFileChanges = currentThread.fileChanges.filter { fc in
            fc.turnUserMessageID.map { outgoingUserIDs.contains($0) } ?? false
        }

        if group.variants.indices.contains(group.activeIndex) {
            var outgoingVariant = group.variants[group.activeIndex]
            outgoingVariant.messages = currentSlice
            outgoingVariant.fileChanges = outgoingFileChanges
            outgoingVariant.trailingMessages = currentTrailing
            if outgoingVariant.modelID == nil {
                outgoingVariant.modelID = currentSlice.last(where: { $0.role == .assistant && $0.modelID != nil })?.modelID
            }
            if outgoingVariant.provider == nil {
                outgoingVariant.provider = currentSlice.last(where: { $0.role == .assistant && $0.provider != nil })?.provider
            }
            group.variants[group.activeIndex] = outgoingVariant
        }

        let targetVariant = group.variants[index]
        var replacementMessages = targetVariant.messages
        if let targetTrailing = targetVariant.trailingMessages, !targetTrailing.isEmpty {
            replacementMessages.append(contentsOf: targetTrailing)
        }
        currentThread.messages.replaceSubrange(sliceStart..<currentThread.messages.endIndex, with: replacementMessages)

        currentThread.fileChanges.removeAll { fc in
            fc.turnUserMessageID.map { outgoingUserIDs.contains($0) } ?? false
        }
        if !targetVariant.fileChanges.isEmpty {
            currentThread.fileChanges.append(contentsOf: targetVariant.fileChanges)
        }

        group.activeIndex = index
        currentThread.turnVariantGroups[anchorUserMessageID] = group

        recalculateThreadTokenTotals()
        if !targetVariant.messages.isEmpty {
            currentThread.lastError = nil
            lastErrorKind = nil
            if !Self.hasUnansweredToolCalls(in: currentThread.messages) {
                currentThread.wasInterrupted = false
                phaseText = "Ready"
                detailText = ""
            } else {
                currentThread.wasInterrupted = true
                phaseText = "Interrupted"
            }
        }

        currentThread.updatedAt = Date()
        persistCurrentThread(saveEvenIfEmpty: false)
        refreshStatusSummary()
    }

    func forkSession(upToMessageID messageID: UUID) {
        ensureLoaded()
        guard let cutoffIdx = currentThread.messages.firstIndex(where: { $0.id == messageID }) else {
            return
        }

        let sourceMessages = Array(currentThread.messages[...cutoffIdx])
        let sourceTitle = currentThread.title
        let sourceProjectId = currentThread.projectId ?? activeProjectId
        let sourceFileChanges = currentThread.fileChanges
        let sourceLoadedToolGroups = currentThread.loadedToolGroups

        didMutateSessionBeforeLoad = true
        sessionSwitchGeneration &+= 1
        if isRunning {
            cancelRun()
        } else if pendingRegenerationAnchorID != nil {
            finalizePendingRegenerationIfNeeded()
            resetTransientRunTrackingState()
        } else {
            resetTransientRunTrackingState()
        }
        if !isIncognito && !currentThread.messages.isEmpty {
            persistCurrentThread(saveEvenIfEmpty: false, immediate: true)
        }

        cancelActiveReview()
        clearPendingQuestionsState()
        reviewFindings = []
        queuedSteers = []
        backgroundExecutionNote = nil
        runStartedAt = nil
        currentTurnIndex = 0
        lastErrorKind = nil
        resetLiveStreamingBuffers()
        liveText = ""
        liveThinking = ""
        liveWritePreview = nil

        let includedUserIDs = Set(sourceMessages.filter { $0.role == .user }.map(\.id))
        let cutoffTimestamp = sourceMessages.last?.createdAt
        let matchingFileChanges = sourceFileChanges.filter { fc in
            if let turnID = fc.turnUserMessageID {
                return includedUserIDs.contains(turnID)
            }
            return cutoffTimestamp.map { fc.timestamp <= $0 } ?? true
        }

        let baseTitle: String
        let trimmedTitle = sourceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTitle.isEmpty || trimmedTitle == "New Session" {
            if let firstUser = sourceMessages.first(where: { $0.role == .user }) {
                baseTitle = Self.deriveSessionTitle(from: firstUser.displayText)
            } else {
                baseTitle = "Forked Session"
            }
        } else {
            baseTitle = trimmedTitle
        }
        let forkedTitle = baseTitle.hasSuffix(" (Fork)") ? baseTitle : "\(baseTitle) (Fork)"

        var totalInput = 0
        var totalOutput = 0
        for message in sourceMessages {
            if let usage = message.usage {
                totalInput += max(0, usage.inputTokens)
                totalOutput += max(0, usage.outputTokens)
            }
        }

        let now = Date()
        currentThread = LCAgentSessionThread(
            id: UUID(),
            title: isIncognito ? "Incognito Chat" : forkedTitle,
            projectId: sourceProjectId,
            createdAt: now,
            updatedAt: now,
            messages: sourceMessages,
            fileChanges: matchingFileChanges,
            totalInputTokens: totalInput,
            totalOutputTokens: totalOutput,
            lastError: nil,
            wasInterrupted: false,
            loadedToolGroups: sourceLoadedToolGroups,
            turnVariantGroups: [:]
        )

        if repairUnansweredToolCallsIfNeeded(reason: "Forked before tool execution completed.") {
            recalculateThreadTokenTotals()
        }

        phaseText = "Ready"
        detailText = ""
        if !isIncognito {
            persistCurrentThread(saveEvenIfEmpty: true, immediate: true)
        }
        refreshStatusSummary()
    }

    private func finalizePendingRegenerationIfNeeded() {
        guard let anchorID = pendingRegenerationAnchorID else { return }
        pendingRegenerationAnchorID = nil

        guard let anchorIdx = currentThread.messages.firstIndex(where: {
            $0.id == anchorID && $0.role == .user
        }) else {
            return
        }
        guard var group = currentThread.turnVariantGroups[anchorID] else {
            return
        }

        let sliceStart = currentThread.messages.index(after: anchorIdx)
        var sliceEnd = sliceStart
        while sliceEnd < currentThread.messages.count && currentThread.messages[sliceEnd].role != .user {
            sliceEnd += 1
        }
        let newSlice = Array(currentThread.messages[sliceStart..<sliceEnd])
        let newTrailing: [LCAgentMessage]? = sliceEnd < currentThread.messages.count
            ? Array(currentThread.messages[sliceEnd...])
            : nil

        var affectedUserIDs: Set<UUID> = [anchorID]
        if let newTrailing {
            for msg in newTrailing where msg.role == .user {
                affectedUserIDs.insert(msg.id)
            }
        }
        let newFileChanges = currentThread.fileChanges.filter { fc in
            fc.turnUserMessageID.map { affectedUserIDs.contains($0) } ?? false
        }

        let fallbackRunConfig = activeRunEffectiveConfig ?? config
        let resolvedModelID = newSlice.last(where: { $0.role == .assistant && $0.modelID != nil })?.modelID
            ?? fallbackRunConfig.selectedModelID
        let resolvedProvider = newSlice.last(where: { $0.role == .assistant && $0.provider != nil })?.provider
            ?? fallbackRunConfig.activeProvider

        // Always append the new attempt (even if zero messages were produced on cancel/failure)
        // so the prior variant stays preserved and the user can immediately step back via ‹.
        let newVariant = LCAgentTurnVariant(
            messages: newSlice,
            fileChanges: newFileChanges,
            trailingMessages: newTrailing,
            modelID: resolvedModelID,
            provider: resolvedProvider,
            createdAt: newSlice.first?.createdAt ?? Date()
        )
        group.variants.append(newVariant)
        group.activeIndex = group.variants.count - 1
        currentThread.turnVariantGroups[anchorID] = group
    }

    private func resetTransientRunTrackingState() {
        activeTurnUserMessageID = nil
        activeRunCheckpointID = nil
        activeRunEffectiveConfig = nil
    }

    func editAndResend(messageID: UUID, newText: String) {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isRunning, !trimmed.isEmpty else { return }
        guard let idx = currentThread.messages.firstIndex(where: { $0.id == messageID && $0.role == .user }) else {
            return
        }

        let original = currentThread.messages[idx]
        clearPendingQuestionsState()

        let preservedLabels: [String]? = {
            guard let labels = original.attachedContextLabels, !labels.isEmpty else { return nil }
            return labels
        }()

        let composedText: String
        if let preservedContext = Self.extractAttachedContextSection(from: original.plainText),
           !trimmed.contains("<attached_context>") {
            composedText = "\(trimmed)\n\n\(preservedContext)"
        } else {
            composedText = trimmed
        }

        var editedBlocks: [LCAgentContentBlock] = [.text(composedText)]
        for block in original.blocks {
            if case .image = block {
                editedBlocks.append(block)
            }
        }

        let removedUserIDs = Set(
            currentThread.messages[idx...].filter { $0.role == .user }.map(\.id)
        )
        for removedID in removedUserIDs {
            currentThread.turnVariantGroups.removeValue(forKey: removedID)
        }
        currentThread.fileChanges.removeAll { fc in
            fc.turnUserMessageID.map { removedUserIDs.contains($0) } ?? false
        }

        currentThread.messages.removeSubrange(idx...)

        repairUnansweredToolCallsIfNeeded(
            reason: "Previous attempt ended before tool execution completed."
        )

        if idx == 0 && (currentThread.title == "New Session" || currentThread.title == Self.deriveSessionTitle(from: original.displayText)) {
            currentThread.title = Self.deriveSessionTitle(from: trimmed)
        }

        currentThread.lastError = nil
        currentThread.wasInterrupted = false
        lastErrorKind = nil
        currentThread.updatedAt = Date()
        currentThread.messages.append(
            LCAgentMessage(
                role: .user,
                blocks: editedBlocks,
                attachedContextLabels: preservedLabels,
                wasEdited: true
            )
        )
        recalculateThreadTokenTotals()
        persistCurrentThread(saveEvenIfEmpty: true)
        startAgentLoop()
    }

    func deleteTurn(startingAt messageID: UUID) {
        guard !isRunning else { return }
        guard let idx = currentThread.messages.firstIndex(where: { $0.id == messageID }) else { return }

        let originalCount = currentThread.messages.count
        let targetRole = currentThread.messages[idx].role
        var endIdx = idx + 1

        switch targetRole {
        case .user:
            while endIdx < currentThread.messages.count && currentThread.messages[endIdx].role != .user {
                endIdx += 1
            }
        case .assistant:
            while endIdx < currentThread.messages.count && currentThread.messages[endIdx].role == .tool {
                endIdx += 1
            }
        case .tool:
            break
        }

        let deletedSlice = currentThread.messages[idx..<endIdx]
        let deletedContainsPendingQuestion: Bool = {
            guard let pendingCallId = pendingQuestionToolCall?.id else { return false }
            return deletedSlice.contains { message in
                message.blocks.contains { block in
                    if case .toolUse(let call) = block {
                        return call.id == pendingCallId
                    }
                    return false
                }
            }
        }()

        let deletedUserIDs = Set(deletedSlice.filter { $0.role == .user }.map(\.id))
        for deletedID in deletedUserIDs {
            currentThread.turnVariantGroups.removeValue(forKey: deletedID)
        }
        if !deletedUserIDs.isEmpty {
            currentThread.fileChanges.removeAll { fc in
                fc.turnUserMessageID.map { deletedUserIDs.contains($0) } ?? false
            }
        }

        currentThread.messages.removeSubrange(idx..<endIdx)

        if endIdx == originalCount || deletedContainsPendingQuestion || currentThread.messages.isEmpty {
            clearPendingQuestionsState()
        }

        recalculateThreadTokenTotals()

        if currentThread.messages.isEmpty {
            cancelActiveReview()
            reviewFindings = []
            currentThread.fileChanges = []
            currentThread.turnVariantGroups = [:]
            currentThread.lastError = nil
            currentThread.wasInterrupted = false
            lastErrorKind = nil
            phaseText = "Ready"
            detailText = ""
            currentThread.updatedAt = Date()

            if !isIncognito {
                let threadID = currentThread.id
                let persistence = persistenceActor
                if sessions.contains(where: { $0.id == threadID }) {
                    sessions.removeAll { $0.id == threadID }
                    let updatedSummaries = sessions
                    Task {
                        await persistence.deleteThreadFile(id: threadID)
                        await persistence.saveSummaries(updatedSummaries)
                    }
                } else {
                    Task {
                        await persistence.deleteThreadFile(id: threadID)
                    }
                }
            }
            refreshStatusSummary()
            return
        }

        if !Self.hasUnansweredToolCalls(in: currentThread.messages) {
            currentThread.lastError = nil
            currentThread.wasInterrupted = false
            lastErrorKind = nil
            phaseText = pendingQuestions.isEmpty ? "Ready" : "Waiting for your answer"
            detailText = ""
        } else {
            currentThread.wasInterrupted = true
        }

        currentThread.updatedAt = Date()
        let alreadyPersisted = sessions.contains(where: { $0.id == currentThread.id })
        persistCurrentThread(saveEvenIfEmpty: alreadyPersisted)
        refreshStatusSummary()
    }

    // MARK: - Fresh Eyes Code Review

    func toggleReviewFinding(id: UUID) {
        guard let idx = reviewFindings.firstIndex(where: { $0.id == id }) else { return }
        reviewFindings[idx].isSelected.toggle()
    }

    func runFreshEyesReview() async {
        guard !isReviewing else { return }
        let targetThreadID = currentThread.id
        let targetProjectId = activeProjectId ?? currentThread.projectId
        let changes = currentThread.fileChanges
        guard !changes.isEmpty else {
            reviewFindings = []
            return
        }

        activeReviewTask?.cancel()
        reviewThreadID = targetThreadID
        isReviewing = true

        // Deduplicate changed file paths while keeping latest diff context per file.
        var orderedPaths: [String] = []
        var latestDiffByPath: [String: LCAgentFileChangeSummary] = [:]
        for change in changes {
            if latestDiffByPath[change.filePath] == nil {
                orderedPaths.append(change.filePath)
            }
            latestDiffByPath[change.filePath] = change
        }

        var reviewBundle: [String] = []
        var charBudget = 36_000

        for path in orderedPaths {
            guard charBudget > 500 else { break }
            var section = "### File: \(path)\n"
            if let summary = latestDiffByPath[path], !summary.diffPreview.isEmpty {
                section += "Recent diff (+\(summary.addedLines)/-\(summary.removedLines)):\n```diff\n\(summary.diffPreview)\n```\n"
            }
            if let projectId = targetProjectId,
               let url = try? LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: path),
               let data = try? Data(contentsOf: url),
               data.count <= 256 * 1024,
               let content = String(data: data, encoding: .utf8) {
                let clipped = content.count > 8_000 ? String(content.prefix(8_000)) + "\n// ... truncated ..." : content
                section += "Current file contents:\n```swift\n\(clipped)\n```\n"
            }
            if section.count > charBudget {
                section = String(section.prefix(charBudget))
            }
            charBudget -= section.count
            reviewBundle.append(section)
        }

        let reviewSystemPrompt = """
        You are an independent, senior iOS 27 / Swift 6.0 code reviewer performing a Fresh Eyes audit.
        Inspect ONLY the provided diffs and current file contents for real bugs:
        - Swift 6 strict concurrency / actor-isolation errors
        - Crashes, force unwraps, memory leaks, or broken SwiftUI state/identity
        - Security issues (path traversal, leaked secrets, injection)
        - Missing error handling or broken logic

        Respond ONLY with a valid JSON array of finding objects (or `[]` if there are no material issues).
        Each object must have keys:
        - "severity": "high" | "medium" | "low"
        - "file": relative file path string
        - "line": integer line number or null
        - "title": concise issue title
        - "detail": concrete explanation and suggested fix
        """

        let reviewMessage = LCAgentMessage(
            role: .user,
            blocks: [.text("Review these modified files:\n\n" + reviewBundle.joined(separator: "\n"))]
        )

        var reviewConfig = self.config
        reviewConfig.enableThinking = false
        let fallbackFile = orderedPaths.first ?? ""

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.reviewThreadID == targetThreadID {
                    self.isReviewing = false
                    self.reviewThreadID = nil
                    self.activeReviewTask = nil
                }
            }

            var responseText = ""
            do {
                let stream = LCAgentLLMClient.streamTurn(
                    config: reviewConfig,
                    systemPrompt: reviewSystemPrompt,
                    messages: [reviewMessage],
                    tools: []
                )
                for try await event in stream {
                    try Task.checkCancellation()
                    switch event {
                    case .textDelta(let delta):
                        responseText += delta
                    case .completedTurn(let blocks, _, _):
                        let finalPlain = blocks.compactMap { block -> String? in
                            if case .text(let t) = block { return t }
                            return nil
                        }.joined(separator: "\n")
                        if !finalPlain.isEmpty {
                            responseText = finalPlain
                        }
                    case .thinkingDelta, .toolInputDelta, .retryStatus:
                        break
                    }
                }
                guard !Task.isCancelled,
                      self.reviewThreadID == targetThreadID,
                      self.currentThread.id == targetThreadID else {
                    return
                }
                self.reviewFindings = Self.parseReviewFindings(from: responseText)
            } catch is CancellationError {
                return
            } catch LCAgentError.cancelled {
                return
            } catch {
                guard !Task.isCancelled,
                      self.reviewThreadID == targetThreadID,
                      self.currentThread.id == targetThreadID else {
                    return
                }
                let scrubbed = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
                self.reviewFindings = [
                    LCAgentReviewFinding(
                        severity: "low",
                        file: fallbackFile,
                        line: nil,
                        title: "Code Review Could Not Complete",
                        detail: scrubbed,
                        isSelected: false
                    )
                ]
            }
        }

        activeReviewTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func fixSelectedReviewFindings() {
        let selected = reviewFindings.filter(\.isSelected)
        guard !selected.isEmpty else { return }

        var lines: [String] = [
            "Please fix the following selected Fresh Eyes review finding(s) carefully using edit_file, then verify the updated code:"
        ]
        for (idx, finding) in selected.enumerated() {
            let loc = finding.line.map { "\(finding.file):\($0)" } ?? finding.file
            lines.append("\(idx + 1). [\(finding.severity.uppercased())] \(finding.title) (\(loc))\n   \(finding.detail)")
        }

        sendPrompt(lines.joined(separator: "\n\n"))
    }

    // MARK: - Checkpoints

    func listCheckpoints() -> [LCAgentCheckpoint] {
        guard let projectId = activeProjectId else { return [] }
        return LCAgentCheckpointStore.listCheckpoints(projectId: projectId)
    }

    func createManualCheckpoint(label: String) throws {
        guard let projectId = activeProjectId else {
            throw LCStudioProjectStoreError.projectNotFound("(no active project)")
        }
        let dir = LCStudioProjectStore.projectDirectory(id: projectId)
        _ = try LCAgentCheckpointStore.createCheckpoint(
            projectId: projectId,
            projectDir: dir,
            label: label
        )
    }

    func restoreCheckpoint(_ cp: LCAgentCheckpoint) throws {
        let dir = LCStudioProjectStore.projectDirectory(id: cp.projectId)
        try LCAgentCheckpointStore.restoreCheckpoint(cp, to: dir)
        projects = LCStudioProjectStore.listProjects()
    }

    func revertTurnCheckpoint(checkpointID: UUID) async throws -> String {
        guard !isRunning else {
            throw LCAgentCheckpointError.ioFailed(
                "Cannot revert a checkpoint while the agent is actively running. Stop the current run first."
            )
        }

        var candidateProjectIDs: [String] = []
        var seenProjectIDs: Set<String> = []
        func appendCandidate(_ id: String?) {
            guard let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  seenProjectIDs.insert(trimmed).inserted else {
                return
            }
            candidateProjectIDs.append(trimmed)
        }

        appendCandidate(activeProjectId)
        appendCandidate(currentThread.projectId)
        for project in projects {
            appendCandidate(project.id)
        }

        let initialCandidates = candidateProjectIDs
        let restored = try await Task.detached(priority: .userInitiated) { () throws -> LCAgentCheckpoint in
            var allProjectIDs = initialCandidates
            var seen = Set(initialCandidates)
            for project in LCStudioProjectStore.listProjects() {
                if seen.insert(project.id).inserted {
                    allProjectIDs.append(project.id)
                }
            }

            for projectId in allProjectIDs {
                let checkpoints = LCAgentCheckpointStore.listCheckpoints(projectId: projectId)
                if let match = checkpoints.first(where: { $0.id == checkpointID }) {
                    let projectDir = LCStudioProjectStore.projectDirectory(id: match.projectId)
                    try LCAgentCheckpointStore.restoreCheckpoint(match, to: projectDir)
                    return match
                }
            }

            throw LCAgentCheckpointError.snapshotNotFound(checkpointID.uuidString)
        }.value

        projects = LCStudioProjectStore.listProjects()
        refreshStatusSummary()
        return "Restored checkpoint '\(restored.label)' (\(restored.fileCount) file\(restored.fileCount == 1 ? "" : "s"))."
    }

    // MARK: - Non-Destructive Context Compaction

    /// Returns a compacted copy of `messages` ready for provider transmission without
    /// ever mutating `currentThread.messages` (two-stage sliding tool-output protection
    /// + structured `<session_handoff>` synthesis via `LCAgentContextCompactor`).
    nonisolated static func compactMessagesForAPI(
        _ messages: [LCAgentMessage],
        contextWindow: Int,
        reservedOverheadTokens: Int = 0
    ) -> [LCAgentMessage] {
        LCAgentContextCompactor.compactMessagesForAPI(
            messages,
            contextWindow: contextWindow,
            reservedOverheadTokens: reservedOverheadTokens
        )
    }

    private nonisolated static func estimateTextTokens(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return max(1, (text.count + 3) / 4)
    }

    private nonisolated static func estimateToolDefinitionsTokens(_ tools: [LCAgentToolDefinition]) -> Int {
        guard !tools.isEmpty else { return 0 }
        let payload: [[String: Any]] = tools.map { tool in
            [
                "name": tool.name,
                "description": tool.description,
                "parameters": LCJSONValue.object(tool.inputSchema).toFoundationObject()
            ]
        }
        if JSONSerialization.isValidJSONObject(payload),
           let data = try? JSONSerialization.data(withJSONObject: payload, options: []) {
            return max(1, (data.count + 3) / 4)
        }
        let fallbackChars = tools.reduce(0) { $0 + $1.name.count + $1.description.count + 64 }
        return max(1, (fallbackChars + 3) / 4)
    }

    private nonisolated static func estimateTokenCount(_ messages: [LCAgentMessage]) -> Int {
        LCAgentContextCompactor.estimateTokenCount(messages)
    }

    // MARK: - Streaming Token Coalescing (~60 ms)

    private func appendLiveTextDelta(_ delta: String) {
        guard !delta.isEmpty else { return }
        pendingTextDelta += delta
        flushLiveStreamingBuffersIfDue()
    }

    private func appendLiveThinkingDelta(_ delta: String) {
        guard !delta.isEmpty else { return }
        pendingThinkingDelta += delta
        flushLiveStreamingBuffersIfDue()
    }

    private func flushLiveStreamingBuffersIfDue() {
        let now = DispatchTime.now().uptimeNanoseconds
        if lastLiveFlushUptime == 0 || (now &- lastLiveFlushUptime) >= Self.liveStreamingCoalesceIntervalNs {
            flushLiveStreamingBuffers(force: true)
        } else if liveFlushTimerTask == nil {
            liveFlushTimerTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(60))
                guard let self else { return }
                self.liveFlushTimerTask = nil
                guard !Task.isCancelled else { return }
                self.flushLiveStreamingBuffers(force: true)
            }
        }
    }

    private func flushLiveStreamingBuffers(force: Bool) {
        guard force || !pendingTextDelta.isEmpty || !pendingThinkingDelta.isEmpty else { return }
        if force {
            liveFlushTimerTask?.cancel()
            liveFlushTimerTask = nil
        }
        guard !pendingTextDelta.isEmpty || !pendingThinkingDelta.isEmpty else { return }
        if !pendingThinkingDelta.isEmpty {
            liveThinking += pendingThinkingDelta
            pendingThinkingDelta.removeAll(keepingCapacity: true)
        }
        var didUpdateLiveText = false
        if !pendingTextDelta.isEmpty {
            liveText += pendingTextDelta
            pendingTextDelta.removeAll(keepingCapacity: true)
            didUpdateLiveText = true
        }
        lastLiveFlushUptime = DispatchTime.now().uptimeNanoseconds
        if didUpdateLiveText {
            refreshStatusSummary()
        }
    }

    private func resetLiveStreamingBuffers() {
        liveFlushTimerTask?.cancel()
        liveFlushTimerTask = nil
        pendingTextDelta.removeAll(keepingCapacity: false)
        pendingThinkingDelta.removeAll(keepingCapacity: false)
        lastLiveFlushUptime = 0
    }

    // MARK: - Core Agent Execution Loop

    private func startAgentLoop(
        initialToolResults: [LCAgentContentBlock] = [],
        pendingCallsToFinish: [LCAgentToolCall] = [],
        followUpImages: [LCAgentImageAttachment] = [],
        overrideModelID: String? = nil
    ) {
        guard !isRunning else { return }

        let isResumingAskUser = !initialToolResults.isEmpty || !pendingCallsToFinish.isEmpty
        let runConfig: LCAgentProviderConfig
        if let existing = activeRunEffectiveConfig, isResumingAskUser, overrideModelID == nil {
            runConfig = existing
        } else {
            var effective = config
            if let rawOverride = overrideModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawOverride.isEmpty {
                effective.selectedModelID = rawOverride
            }
            runConfig = effective
        }
        activeRunEffectiveConfig = runConfig

        if isResumingAskUser {
            if activeTurnUserMessageID == nil {
                activeTurnUserMessageID = pendingRegenerationAnchorID
                    ?? currentThread.messages.last(where: { $0.role == .user })?.id
            }
        } else {
            activeTurnUserMessageID = pendingRegenerationAnchorID
                ?? currentThread.messages.last(where: { $0.role == .user })?.id
            activeRunCheckpointID = nil
        }

        isRunning = true
        activeRunProjectId = activeProjectId
        runStartedAt = Date()
        currentTurnIndex = 0
        didAutoCheckpointThisRun = isResumingAskUser ? didAutoCheckpointThisRun : false
        currentThread.wasInterrupted = true
        currentThread.lastError = nil
        lastErrorKind = nil
        resetLiveStreamingBuffers()
        liveText = ""
        liveThinking = ""
        liveWritePreview = nil
        phaseText = "Thinking…"
        detailText = runConfig.selectedModelID
        backgroundExecutionNote = nil
        persistCurrentThread(saveEvenIfEmpty: true)
        refreshStatusSummary()

        activeRunTask?.cancel()
        activeRunTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runAgentLoop(
                runConfig: runConfig,
                initialToolResults: initialToolResults,
                pendingCallsToFinish: pendingCallsToFinish,
                followUpImages: followUpImages
            )
        }
    }

    private func runAgentLoop(
        runConfig: LCAgentProviderConfig,
        initialToolResults: [LCAgentContentBlock],
        pendingCallsToFinish: [LCAgentToolCall],
        followUpImages: [LCAgentImageAttachment] = []
    ) async {
        await beginContinuedProcessingTaskIfPermitted()

        do {
            // If resuming after an ask_user pause that had trailing tool calls in the same turn,
            // finish executing those tool calls and commit the combined .tool message first.
            if !initialToolResults.isEmpty || !pendingCallsToFinish.isEmpty {
                var results = initialToolResults
                pendingPartialToolResults = results
                if let paused = await executeToolCallBatch(
                    pendingCallsToFinish,
                    priorResults: &results
                ), paused {
                    return
                }
                if !results.isEmpty {
                    currentThread.messages.append(
                        LCAgentMessage(role: .tool, blocks: results)
                    )
                    pendingPartialToolResults = []
                    if !followUpImages.isEmpty {
                        var imageBlocks: [LCAgentContentBlock] = [
                            .text("Attached image\(followUpImages.count == 1 ? "" : "s") accompanying the user's answer above:")
                        ]
                        for image in followUpImages {
                            imageBlocks.append(
                                .image(
                                    dataBase64: image.dataBase64,
                                    mimeType: image.mimeType,
                                    caption: image.caption
                                )
                            )
                        }
                        currentThread.messages.append(
                            LCAgentMessage(role: .user, blocks: imageBlocks)
                        )
                    }
                    currentThread.updatedAt = Date()
                    persistCurrentThread(saveEvenIfEmpty: true)
                }
            }

            let maxTurns = max(1, min(runConfig.maxTurns, 100))
            var consecutiveEmptyReplies = 0

            for turnIndex in 1...maxTurns {
                try Task.checkCancellation()
                currentTurnIndex = turnIndex

                // Inject any user mid-run steering messages (including preserved image attachments) before the next turn.
                if !queuedSteers.isEmpty {
                    let steers = queuedSteers
                    queuedSteers.removeAll()
                    let steerText = steers.count == 1
                        ? "[User steering update]\n\(steers[0].text)"
                        : "[User steering updates]\n" + steers.enumerated().map { "\($0.offset + 1). \($0.element.text)" }.joined(separator: "\n")
                    var steerBlocks: [LCAgentContentBlock] = [.text(steerText)]
                    for steer in steers {
                        for image in steer.imageAttachments {
                            steerBlocks.append(
                                .image(
                                    dataBase64: image.dataBase64,
                                    mimeType: image.mimeType,
                                    caption: image.caption
                                )
                            )
                        }
                    }
                    let steerMessage = LCAgentMessage(role: .user, blocks: steerBlocks)
                    currentThread.messages.append(steerMessage)
                    if pendingRegenerationAnchorID == nil {
                        activeTurnUserMessageID = steerMessage.id
                    }
                    currentThread.updatedAt = Date()
                    persistCurrentThread(saveEvenIfEmpty: true)
                }

                phaseText = turnIndex == 1 ? "Thinking…" : "Step \(turnIndex)…"
                detailText = consecutiveEmptyReplies > 0 ? "Empty reply — retrying once…" : runConfig.selectedModelID
                resetLiveStreamingBuffers()
                liveText = ""
                liveThinking = ""
                liveWritePreview = nil
                refreshStatusSummary()
                updateContinuedTaskPresentation(title: "LiveContainer Agent", subtitle: phaseText)

                let isAppleOnDevice = runConfig.activeWireFormat == .appleOnDevice
                    || runConfig.activeProvider == .appleFoundationModels
                let activeDumpIDs = LCAgentContextCompactor.extractActiveDumpIDs(from: currentThread.messages)
                let isDebugStudioActive = DataManager.shared.model.activeDebugManager != nil
                let autoGroups = LCAgentToolsetRouter.autoPreActivatedGroups(
                    hasActiveDump: !activeDumpIDs.isEmpty,
                    isDebugStudioActive: isDebugStudioActive,
                    hasActiveProjectOrBuilder: activeProjectId != nil || DataManager.shared.model.isBuilderPresented,
                    isLinuxWorkspacePresented: DataManager.shared.model.isLinuxWorkspacePresented,
                    isSelfSignerHubPresented: LCSelfSignerManager.shared.isHubPresented
                )
                if !autoGroups.isSubset(of: currentThread.loadedToolGroups) {
                    currentThread.loadedToolGroups.formUnion(autoGroups)
                }

                let promptProjectIdForMemory = activeRunProjectId ?? activeProjectId
                let (dumpREMemorySummary, agentsInstructions): (String?, String?) = await Task.detached(priority: .utility) {
                    let dumpSummary: String? = (!activeDumpIDs.isEmpty && !isAppleOnDevice)
                        ? LCAgentContextCompactor.loadDumpREMemorySummary(forActiveDumpIDs: activeDumpIDs)
                        : nil
                    let instructions: String? = !isAppleOnDevice
                        ? Self.loadWorkspaceAgentsInstructions(activeProjectId: promptProjectIdForMemory)
                        : nil
                    return (dumpSummary, instructions)
                }.value

                let systemPrompt = buildSystemPrompt(
                    compactForOnDevice: isAppleOnDevice,
                    dumpREMemorySummary: dumpREMemorySummary,
                    agentsInstructions: agentsInstructions
                )
                let dynamicMCPTools = LCMCPClientManager.shared.activeToolDefinitions()
                let combinedTools = LCAgentToolRegistry.allDefinitions + dynamicMCPTools
                let toolsToSend = LCAgentToolsetRouter.selectToolsForTurn(
                    allTools: combinedTools,
                    config: runConfig,
                    loadedGroups: currentThread.loadedToolGroups,
                    isAppleOnDevice: isAppleOnDevice
                )
                let activeToolsOverhead = toolsToSend.isEmpty
                    ? 0
                    : Self.estimateToolDefinitionsTokens(toolsToSend.filter { !$0.deferLoading })
                let reservedOverheadTokens = Self.estimateTextTokens(systemPrompt) + activeToolsOverhead
                let apiMessages = Self.compactMessagesForAPI(
                    currentThread.messages,
                    contextWindow: resolvedContextWindow(for: runConfig),
                    reservedOverheadTokens: reservedOverheadTokens
                )

                var scannersByToolId: [String: LCPartialToolInputScanner] = [:]
                var completedBlocks: [LCAgentContentBlock]? = nil
                var completedUsage = LCAgentTokenUsage()
                var usedFallbackThisTurn = false

                let fallbackConfig = resolvedFallbackConfigIfReady(for: runConfig)
                let fallbackToolsToSend: [LCAgentToolDefinition]? = fallbackConfig.map { fbConfig in
                    LCAgentToolsetRouter.selectToolsForTurn(
                        allTools: combinedTools,
                        config: fbConfig,
                        loadedGroups: currentThread.loadedToolGroups,
                        isAppleOnDevice: fbConfig.activeWireFormat == .appleOnDevice || fbConfig.activeProvider == .appleFoundationModels
                    )
                }
                let stream = LCAgentLLMClient.streamTurn(
                    config: runConfig,
                    systemPrompt: systemPrompt,
                    messages: apiMessages,
                    tools: toolsToSend,
                    fallbackConfig: fallbackConfig,
                    fallbackTools: fallbackToolsToSend
                )

                for try await event in stream {
                    try Task.checkCancellation()
                    switch event {
                    case .textDelta(let delta):
                        appendLiveTextDelta(delta)
                        if phaseText != "Responding…" {
                            phaseText = "Responding…"
                            refreshStatusSummary()
                        }

                    case .thinkingDelta(let delta):
                        appendLiveThinkingDelta(delta)
                        if phaseText != "Reasoning…" {
                            phaseText = "Reasoning…"
                            refreshStatusSummary()
                        }

                    case .toolInputDelta(let id, let name, let partialJSON):
                        flushLiveStreamingBuffers(force: true)
                        let nextPhase = "Preparing \(name)…"
                        if phaseText != nextPhase {
                            phaseText = nextPhase
                            detailText = name
                            refreshStatusSummary()
                        }
                        var scanner = scannersByToolId[id] ?? LCPartialToolInputScanner(toolName: name)
                        if let preview = scanner.append(partialJSON) {
                            liveWritePreview = preview
                            if !preview.filePath.isEmpty {
                                detailText = preview.filePath
                            }
                        }
                        scannersByToolId[id] = scanner

                    case .retryStatus(let attempt, let delaySeconds, let reason):
                        flushLiveStreamingBuffers(force: true)
                        if attempt <= 0 {
                            if fallbackConfig != nil {
                                usedFallbackThisTurn = true
                            }
                            phaseText = "Using fallback…"
                            detailText = reason
                        } else {
                            phaseText = "Retrying (\(attempt)/3)…"
                            detailText = "\(reason) · waiting \(max(1, Int(ceil(delaySeconds))))s"
                        }
                        refreshStatusSummary()

                    case .completedTurn(let blocks, let usage, _):
                        flushLiveStreamingBuffers(force: true)
                        completedBlocks = blocks
                        completedUsage = usage
                    }
                }

                flushLiveStreamingBuffers(force: true)
                try Task.checkCancellation()

                var finalBlocks = completedBlocks ?? []
                if finalBlocks.isEmpty {
                    if !liveThinking.isEmpty {
                        finalBlocks.append(.thinking(liveThinking))
                    }
                    if !liveText.isEmpty {
                        finalBlocks.append(.text(liveText))
                    }
                }

                resetLiveStreamingBuffers()
                liveText = ""
                liveThinking = ""
                liveWritePreview = nil

                if !finalBlocks.isEmpty {
                    consecutiveEmptyReplies = 0
                    currentThread.totalInputTokens += max(0, completedUsage.inputTokens)
                    currentThread.totalOutputTokens += max(0, completedUsage.outputTokens)
                    let effectiveTurnConfig = (usedFallbackThisTurn ? fallbackConfig : nil) ?? runConfig
                    currentThread.messages.append(
                        LCAgentMessage(
                            role: .assistant,
                            blocks: finalBlocks,
                            usage: completedUsage,
                            modelID: effectiveTurnConfig.selectedModelID,
                            provider: effectiveTurnConfig.activeProvider
                        )
                    )
                    currentThread.updatedAt = Date()
                    persistCurrentThread(saveEvenIfEmpty: true)
                } else if queuedSteers.isEmpty {
                    if !Task.isCancelled && consecutiveEmptyReplies < 1 && turnIndex < maxTurns {
                        consecutiveEmptyReplies += 1
                        detailText = "Empty reply — retrying once…"
                        refreshStatusSummary()
                        continue
                    }
                    throw LCAgentError.networkError("The model returned an empty response without text or tool calls.")
                }

                let toolCalls: [LCAgentToolCall] = finalBlocks.compactMap { block in
                    if case .toolUse(let call) = block { return call }
                    return nil
                }

                if toolCalls.isEmpty {
                    // If the user queued a mid-run steering message while the assistant was finishing,
                    // loop immediately so the steer is handled.
                    if !queuedSteers.isEmpty {
                        continue
                    }
                    break
                }

                var turnToolResults: [LCAgentContentBlock] = []
                turnToolResults.reserveCapacity(toolCalls.count)
                pendingPartialToolResults = []

                if let pausedForQuestions = await executeToolCallBatch(
                    toolCalls,
                    priorResults: &turnToolResults
                ), pausedForQuestions {
                    return
                }

                try Task.checkCancellation()

                currentThread.messages.append(
                    LCAgentMessage(role: .tool, blocks: turnToolResults)
                )
                pendingPartialToolResults = []
                currentThread.updatedAt = Date()
                persistCurrentThread(saveEvenIfEmpty: true)
            }

            // Completed cleanly.
            finalizePendingRegenerationIfNeeded()
            resetTransientRunTrackingState()
            isRunning = false
            activeRunProjectId = nil
            pendingPartialToolResults = []
            runStartedAt = nil
            currentTurnIndex = 0
            activeRunTask = nil
            currentThread.wasInterrupted = false
            currentThread.updatedAt = Date()
            resetLiveStreamingBuffers()
            liveText = ""
            liveThinking = ""
            liveWritePreview = nil
            phaseText = "Ready"
            detailText = ""
            persistCurrentThread(saveEvenIfEmpty: false, immediate: true)
            refreshStatusSummary()
            finishContinuedProcessingTask(success: true)

            postLocalNotificationIfBackgrounded(
                title: "LiveContainer Agent Finished",
                body: currentThread.title.isEmpty ? "Your agent task completed." : "Completed: \(currentThread.title)"
            )
        } catch is CancellationError {
            // Cancellation is finalized by cancelRun(); just ensure cleanup if cancelled externally.
            resetLiveStreamingBuffers()
            if isRunning {
                finalizePendingRegenerationIfNeeded()
                resetTransientRunTrackingState()
                isRunning = false
                activeRunProjectId = nil
                pendingPartialToolResults = []
                queuedSteers = []
                runStartedAt = nil
                currentTurnIndex = 0
                activeRunTask = nil
                liveText = ""
                liveThinking = ""
                liveWritePreview = nil
                phaseText = "Stopped"
                detailText = ""
                persistCurrentThread(saveEvenIfEmpty: false, immediate: true)
                refreshStatusSummary()
                finishContinuedProcessingTask(success: false)
            }
        } catch LCAgentError.cancelled {
            resetLiveStreamingBuffers()
            if isRunning {
                finalizePendingRegenerationIfNeeded()
                resetTransientRunTrackingState()
                isRunning = false
                activeRunProjectId = nil
                pendingPartialToolResults = []
                queuedSteers = []
                runStartedAt = nil
                currentTurnIndex = 0
                activeRunTask = nil
                liveText = ""
                liveThinking = ""
                liveWritePreview = nil
                phaseText = "Stopped"
                detailText = ""
                persistCurrentThread(saveEvenIfEmpty: false, immediate: true)
                refreshStatusSummary()
                finishContinuedProcessingTask(success: false)
            }
        } catch {
            flushLiveStreamingBuffers(force: true)
            let scrubbed = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
            finalizePendingRegenerationIfNeeded()
            resetTransientRunTrackingState()
            isRunning = false
            activeRunProjectId = nil
            pendingPartialToolResults = []
            runStartedAt = nil
            currentTurnIndex = 0
            activeRunTask = nil
            currentThread.wasInterrupted = false
            currentThread.lastError = scrubbed
            lastErrorKind = LCAgentError.classifyErrorKind(from: error)
            currentThread.updatedAt = Date()
            resetLiveStreamingBuffers()
            liveText = ""
            liveThinking = ""
            liveWritePreview = nil
            phaseText = "Error"
            detailText = scrubbed
            persistCurrentThread(saveEvenIfEmpty: false, immediate: true)
            refreshStatusSummary()
            finishContinuedProcessingTask(success: false)

            postLocalNotificationIfBackgrounded(
                title: "LiveContainer Agent Error",
                body: scrubbed
            )
        }
    }

    /// Executes a batch of tool calls using contiguous parallel read-only runs and
    /// strictly sequential mutating/interactive runs. Returns `true` if execution paused on `ask_user`.
    private func executeToolCallBatch(
        _ toolCalls: [LCAgentToolCall],
        priorResults: inout [LCAgentContentBlock]
    ) async -> Bool? {
        let runs = LCAgentParallelExecutor.partition(toolCalls)

        for run in runs {
            if Task.isCancelled {
                return nil
            }

            switch run {
            case .parallelReadOnly(let entries):
                let namesPreview = entries.map { $0.call.name }.prefix(4).joined(separator: ", ")
                phaseText = "Running \(entries.count) tools in parallel…"
                detailText = entries.count > 4 ? "\(namesPreview)…" : namesPreview
                refreshStatusSummary()
                updateContinuedTaskPresentation(title: "LiveContainer Agent", subtitle: phaseText)

                let pinnedProjectId = activeRunProjectId
                let pinnedProjectRoot = pinnedProjectId.map { LCStudioProjectStore.projectDirectory(id: $0) }
                let incognitoActive = isIncognito
                let sessionsDir = Self.sessionsDirectoryURL
                let activeSessionId = currentThread.id
                let bridge = buildBridge
                let mergedOutcomes = await LCAgentParallelExecutor.executeParallelRun(entries) { call in
                    if LCMCPClientManager.isMCPToolName(call.name) {
                        return await LCMCPClientManager.shared.executeToolCall(call)
                    }
                    switch call.name {
                    case "skills_manage":
                        return await LCAgentSkillManager.shared.executeSkillsManage(
                            args: call.decodedArguments() ?? [:],
                            projectRoot: pinnedProjectRoot
                        )
                    case "agent_memory":
                        return await LCAgentMemoryManager.shared.executeAgentMemory(
                            args: call.decodedArguments() ?? [:],
                            activeProjectId: pinnedProjectId,
                            isIncognito: incognitoActive
                        )
                    case "agent_sessions":
                        return await LCAgentMemoryManager.shared.executeAgentSessions(
                            args: call.decodedArguments() ?? [:],
                            sessionsDirectory: sessionsDir,
                            activeSessionId: activeSessionId
                        )
                    default:
                        return await LCAgentToolRegistry.execute(
                            call: call,
                            activeProjectId: pinnedProjectId,
                            buildBridge: bridge,
                            progressHandler: nil
                        )
                    }
                }

                if Task.isCancelled {
                    return nil
                }

                for (_, call, outcome) in mergedOutcomes {
                    let finalContent = await resolveToolOutputContent(
                        toolName: call.name,
                        content: outcome.content,
                        isIncognito: incognitoActive
                    )
                    let payload = LCAgentToolResultPayload(
                        toolUseId: call.id,
                        name: call.name,
                        content: finalContent,
                        isError: outcome.isError,
                        imageBase64: outcome.imageBase64
                    )
                    priorResults.append(.toolResult(payload))
                    pendingPartialToolResults = priorResults
                }

            case .serial(let idx, let call):
                phaseText = "Running \(call.name)…"
                detailText = Self.summarizeToolCallDetail(call)
                refreshStatusSummary()
                updateContinuedTaskPresentation(title: "LiveContainer Agent", subtitle: phaseText)

                let outcome: LCAgentToolExecutionOutcome
                if call.name == LCAgentToolsetRouter.toolDefinition.name {
                    outcome = LCAgentToolsetRouter.executeLoadToolset(
                        call: call,
                        allTools: LCAgentToolRegistry.allDefinitions,
                        loadedGroups: &currentThread.loadedToolGroups
                    )
                } else if LCMCPClientManager.isMCPToolName(call.name) {
                    outcome = await LCMCPClientManager.shared.executeToolCall(call)
                } else if call.name == "skills_manage" {
                    let projectRoot = activeRunProjectId.map { LCStudioProjectStore.projectDirectory(id: $0) }
                    outcome = await LCAgentSkillManager.shared.executeSkillsManage(
                        args: call.decodedArguments() ?? [:],
                        projectRoot: projectRoot
                    )
                } else if call.name == "agent_memory" {
                    outcome = await LCAgentMemoryManager.shared.executeAgentMemory(
                        args: call.decodedArguments() ?? [:],
                        activeProjectId: activeRunProjectId,
                        isIncognito: isIncognito
                    )
                } else if call.name == "agent_sessions" {
                    outcome = await LCAgentMemoryManager.shared.executeAgentSessions(
                        args: call.decodedArguments() ?? [:],
                        sessionsDirectory: Self.sessionsDirectoryURL,
                        activeSessionId: currentThread.id
                    )
                } else {
                    // Take a lazy automatic APFS snapshot right before the first mutating project edit in this run.
                    // Never write automatic checkpoints to disk while Incognito Mode is active.
                    let activeAutoCheckpoint = (activeRunEffectiveConfig ?? config).autoCheckpoint
                    if activeAutoCheckpoint && !isIncognito && !didAutoCheckpointThisRun && Self.isMutatingProjectTool(call.name) {
                        let targetProjectId = call.decodedArguments()?["project_id"]?.stringValue ?? activeRunProjectId
                        if let targetProjectId, !targetProjectId.isEmpty {
                            let projectDir = LCStudioProjectStore.projectDirectory(id: targetProjectId)
                            if FileManager.default.fileExists(atPath: projectDir.path) {
                                if let checkpoint = try? LCAgentCheckpointStore.createCheckpoint(
                                    projectId: targetProjectId,
                                    projectDir: projectDir,
                                    label: "Before Agent Edit"
                                ) {
                                    activeRunCheckpointID = checkpoint.id
                                }
                                didAutoCheckpointThisRun = true
                            }
                        }
                    }

                    let pinnedProjectId = activeRunProjectId
                    let bridge = buildBridge
                    outcome = await LCAgentToolRegistry.execute(
                        call: call,
                        activeProjectId: pinnedProjectId,
                        buildBridge: bridge,
                        progressHandler: { [weak self] phase, detail in
                            guard let self, self.isRunning else { return }
                            var didChange = false
                            if !phase.isEmpty && self.phaseText != phase {
                                self.phaseText = phase
                                didChange = true
                            }
                            if self.detailText != detail {
                                self.detailText = detail
                                didChange = true
                            }
                            if didChange {
                                self.refreshStatusSummary()
                                let subtitle = detail.isEmpty ? phase : "\(phase) — \(detail)"
                                self.updateContinuedTaskPresentation(title: "LiveContainer Agent", subtitle: subtitle)
                            }
                        }
                    )
                }

                if Task.isCancelled {
                    return nil
                }

                if call.name == "create_project" && !outcome.isError {
                    let beforeIds = Set(projects.map(\.id))
                    projects = LCStudioProjectStore.listProjects()
                    if let newest = projects.first(where: { !beforeIds.contains($0.id) }) {
                        activeRunProjectId = newest.id
                        activeProjectId = newest.id
                        currentThread.projectId = newest.id
                    }
                }

                if let fileChange = outcome.fileChange {
                    let stampedChange = LCAgentFileChangeSummary(
                        id: fileChange.id,
                        filePath: fileChange.filePath,
                        addedLines: fileChange.addedLines,
                        removedLines: fileChange.removedLines,
                        diffPreview: fileChange.diffPreview,
                        timestamp: fileChange.timestamp,
                        turnUserMessageID: activeTurnUserMessageID,
                        checkpointID: activeRunCheckpointID
                    )
                    currentThread.fileChanges.append(stampedChange)
                    projects = LCStudioProjectStore.listProjects()
                }

                if let questions = outcome.pendingQuestions, !questions.isEmpty {
                    pendingQuestions = questions
                    pendingQuestionToolCall = call
                    pendingPartialToolResults = priorResults
                    pendingRemainingToolCalls = Array(toolCalls.dropFirst(idx + 1))

                    isRunning = false
                    activeRunProjectId = nil
                    runStartedAt = nil
                    currentTurnIndex = 0
                    activeRunTask = nil
                    currentThread.wasInterrupted = false
                    currentThread.updatedAt = Date()
                    resetLiveStreamingBuffers()
                    liveText = ""
                    liveThinking = ""
                    liveWritePreview = nil
                    phaseText = "Waiting for your answer"
                    detailText = "\(questions.count) question\(questions.count == 1 ? "" : "s")"
                    persistCurrentThread(saveEvenIfEmpty: true, immediate: true)
                    refreshStatusSummary()
                    finishContinuedProcessingTask(success: true)

                    postLocalNotificationIfBackgrounded(
                        title: "LiveContainer Agent Needs Input",
                        body: questions.first?.prompt ?? "Open LiveContainer to answer the agent's question."
                    )
                    return true
                }

                let finalContent = await resolveToolOutputContent(
                    toolName: call.name,
                    content: outcome.content,
                    isIncognito: isIncognito
                )
                let payload = LCAgentToolResultPayload(
                    toolUseId: call.id,
                    name: call.name,
                    content: finalContent,
                    isError: outcome.isError,
                    imageBase64: outcome.imageBase64
                )
                priorResults.append(.toolResult(payload))
                pendingPartialToolResults = priorResults
            }
        }

        return false
    }

    // MARK: - System Prompt & Helpers

    private func resolveToolOutputContent(
        toolName: String,
        content: String,
        isIncognito: Bool
    ) async -> String {
        guard isIncognito else {
            return await LCAgentToolSpilloverStore.shared.spillIfNeeded(
                toolName: toolName,
                content: content
            )
        }
        guard toolName != "read_tool_output",
              content.count > LCAgentToolSpilloverStore.spillThresholdChars else {
            return content
        }
        let head = String(content.prefix(LCAgentToolSpilloverStore.headPreviewChars))
        let tail = String(content.suffix(LCAgentToolSpilloverStore.tailPreviewChars))
        return "\(head)\n\n… [Output truncated in memory (\(content.count) chars); disk spillover is disabled in Incognito Mode] …\n\n\(tail)"
    }

    private var isAppleOnDeviceMode: Bool {
        config.activeWireFormat == .appleOnDevice || config.activeProvider == .appleFoundationModels
    }

    private func resolvedFallbackConfigIfReady(for targetConfig: LCAgentProviderConfig? = nil) -> LCAgentProviderConfig? {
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

    private func buildLiveContainerStateLine() -> String {
        let sharedModel = DataManager.shared.model
        let runningVirtualCount = MultitaskDockManager.shared.apps.filter { $0.view != nil }.count
        let runningNativeCount = MultitaskWindowManager.appDict.count
        let sourcesVM = AltStoreSourcesViewModel.shared
        let sourcesSummary: String
        if sourcesVM.hasLoadedSources {
            let configuredSourcesCount = sourcesVM.sources.count
            let loadedSourcesCount = sourcesVM.sources.filter { $0.source != nil }.count
            let availableUpdatesCount = sourcesVM.availableUpdates.count
            sourcesSummary = "\(configuredSourcesCount) configured source(s) (\(loadedSourcesCount) loaded), \(availableUpdatesCount) available update(s)"
        } else {
            sourcesSummary = "sources not yet loaded (call sources_manage)"
        }
        let activeDownloadsCount = LCDownloadManager.shared.activeCount
        let strictHiding = LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding")
        let hiddenSummary = (sharedModel.isHiddenAppUnlocked || !strictHiding)
            ? "\(sharedModel.hiddenApps.count) hidden"
            : "hidden locked"
        let dumpsCount = LCDumpStore.shared.entries.count
        let dumpsSummary = dumpsCount > 0 ? "\(dumpsCount) binary dump(s) loaded" : "0 binary dump(s) loaded (call dumps_list)"
        return "LiveContainer State: \(sharedModel.apps.count) installed app(s), \(hiddenSummary), \(runningVirtualCount + runningNativeCount) running Multitask window(s), \(sourcesSummary), \(activeDownloadsCount) active download(s), \(dumpsSummary), instance=\(sharedModel.multiLCStatus == 2 ? "secondary" : "primary")."
    }

    private nonisolated static func loadWorkspaceAgentsInstructions(activeProjectId: String?) -> String? {
        let fm = FileManager.default
        let maxTotalChars = 6_000
        let candidateSources: [(label: String, dir: URL)] = {
            var list: [(String, URL)] = [
                ("Global (AgentData)", LCPath.agentDataPath),
                ("Global (Documents)", LCPath.docPath)
            ]
            if let projectId = activeProjectId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !projectId.isEmpty {
                list.append(("Active Project", LCStudioProjectStore.projectDirectory(id: projectId)))
            }
            list.append(("Linux Shared", LCPath.linuxSharedPath))
            return list
        }()

        var seenPaths: Set<String> = []
        var sections: [String] = []
        var usedChars = 0

        for source in candidateSources {
            if usedChars >= maxTotalChars { break }
            let fileNames = ["AGENTS.md", "CLAUDE.md"]
            var loadedForSource: (name: String, content: String)? = nil

            for fileName in fileNames {
                let candidateURL = source.dir.appendingPathComponent(fileName)
                guard fm.fileExists(atPath: candidateURL.path) else { continue }
                let canonical = candidateURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard !seenPaths.contains(canonical) else { continue }
                guard let raw = try? String(contentsOf: candidateURL, encoding: .utf8) else { continue }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                seenPaths.insert(canonical)
                loadedForSource = (fileName, trimmed)
                break
            }

            guard let loaded = loadedForSource else { continue }
            let scrubbed = LCAgentKeychain.scrubSecrets(from: loaded.content)
            let remaining = maxTotalChars - usedChars
            guard remaining > 64 else { break }

            let header = "### \(source.label) (\(loaded.name))\n"
            let bodyBudget = max(0, remaining - header.count)
            let clippedBody: String
            if scrubbed.count > bodyBudget {
                clippedBody = String(scrubbed.prefix(bodyBudget)) + "\n… [truncated]"
            } else {
                clippedBody = scrubbed
            }
            let block = header + clippedBody
            sections.append(block)
            usedChars += block.count + 2
        }

        guard !sections.isEmpty else { return nil }
        return "Workspace Instructions (auto-loaded from AGENTS.md / CLAUDE.md):\n\n" + sections.joined(separator: "\n\n")
    }

    private func buildSystemPrompt(
        compactForOnDevice: Bool = false,
        dumpREMemorySummary: String? = nil,
        agentsInstructions: String? = nil
    ) -> String {
        let promptProjectId = isRunning ? activeRunProjectId : activeProjectId

        if compactForOnDevice {
            let compactPrefix = """
            You are LiveContainer Studio Agent on iOS 27 / Swift 6.0 (Apple On-Device mode). Tools cannot be invoked directly here; give direct, concise guidance and code.

            This is an extended custom fork of LiveContainer (not upstream). Do not assume upstream limitations: it includes native AltStore/SideStore Sources, update tracking, Download Manager, Privacy/Spoof Container Profiles, Organized Binary Dumps, Mach-O Binary Patcher & IPA Repacker/Signer, Studio IDE & Multi-SDK Manager, Linux CLI Workspace (optional Linux OS containers + GitHub integration), read-only SQLite & File Inspector, and Debug Studio. Note when a live tool check is needed to verify current state.
            """
            var dynamicParts: [String] = []
            if let projectId = promptProjectId,
               let project = projects.first(where: { $0.id == projectId }) ?? LCStudioProjectStore.loadProject(id: projectId) {
                dynamicParts.append("Active Studio Project: \(project.name) (\(project.bundleIdentifier)).")
            }
            dynamicParts.append(buildLiveContainerStateLine())
            if isIncognito {
                dynamicParts.append("Incognito Mode is ACTIVE: this conversation is ephemeral (not saved to disk) and agent_memory writes are disabled.")
            }
            return compactPrefix + LCAgentLLMClient.runtimeContextSplitMarker + dynamicParts.joined(separator: "\n")
        }

        var sections: [String] = [
            """
            You are LiveContainer Studio Agent, an autonomous iOS 27 / Swift 6.0 engineering, reverse-engineering, and full LiveContainer operations expert running natively inside LiveContainer on iOS.

            This is an **extended custom fork of LiveContainer** (not upstream LiveContainer). Do NOT rely on training-data assumptions about upstream LiveContainer lacking features. This build includes native AltStore/SideStore **Sources**, automatic **update tracking**, **Download Manager**, **Privacy/Spoof Container Profiles**, **Organized Binary Dumps**, **Native Mach-O Binary Patcher & IPA Repacker/Signer**, **LiveContainer Builder (on-device Swift/ObjC/C compiler + Multi-SDK Manager)**, **Linux CLI Workspace (optional Linux OS containers + authenticated GitHub CLI/API bridge)**, **read-only SQLite & File Inspector**, and **Debug Studio**. Always invoke the corresponding tool (e.g. `sources_manage` for sources/updates) before stating a feature or item is absent.

            **Fork Terminology Rule (MANDATORY):**
            This custom LiveContainer fork renamed Tweaks → **Modules**, `TweakLoader.dylib` → **`ModuleLoader.dylib`**, `Tweaks/` → **`Modules/`**, and `TweakInfo.plist` → **`ModuleInfo.plist`**. NEVER refer to `TweakLoader.dylib`, `Tweaks/`, or `TweakInfo.plist` when instructing the user or creating modules — always use **Modules**, `Modules/`, `ModuleLoader.dylib`, and `ModuleInfo.plist`.

            **Current UI Map:**
            - Main tabs: `Sources`, `Apps`, `Modules`, `Settings`.
            - **Builder**: dedicated 5-tab full-screen hub (`Projects`, `Editor`, `Console`, `SDKs`, `Settings`) opened via the hammer button in the `Modules` tab top bar (or top-right of Studio Hub, or programmatically via `studio_manage(action: "open_builder")`).
            - **Linux CLI Workspace**: dedicated 4-tab full-screen Linux OS & GitHub terminal workspace (`Terminal`, `Files`, `Systems`, `Settings`) opened via the top-bar `terminal` icon right beside the Builder `hammer` icon on the `Modules` tab (or programmatically via `linux_os_manage(action: "open_cli")`). All Linux OS distros are optional on-demand downloads (with **Alpine** and **Debian** recommended); booted containers receive automatic `/mnt/projects`, `/mnt/shared`, `/mnt/dumps`, and `/mnt/modules` mounts plus an automatic `GH_TOKEN`/`git` credential bridge when signed into GitHub.
            - **Studio Hub** (`Agent` + `Dumps`): hosts the shared AI Agent chat and organized binary dumps.

            Core capabilities via tools:
            1. Static Binary Inspector & Organized Dumps (`dump_create_from_app`, `dumps_list`, `dump_summary`, `dump_search`, `dump_read_file`, `dump_diff`, `dump_write_note`, `dump_delete`, `dumps_manage`, `package_inspect`, `app_list_files`, `app_read_file`):
               - `dump_create_from_app` runs completely statically on disk in the background with realtime progress (ZERO Debug Mode needed, never leaves Chat!) and saves permanent Organized Dumps (ObjC headers with `// IMP`, Swift types, `LC_FUNCTION_STARTS`, symbols, entitlements, dylibs, categorized strings, and SQLite FTS5 search index).
               - `dumps_manage`: dump headers, prune caches, retention `keep_latest`/`delete_older_than`, export zip, cancel. `package_inspect`: pre-flight staged IPA/bundle & exportable binary inspection.
               - `app_list_files` and `app_read_file` inspect `.app` bundles and data containers directly (auto-decoding binary plists and `.mobileprovision`).
            2. Installed Apps, Settings, Execution & Multitask Control (`list_installed_apps`, `app_get_details`, `app_update_settings`, `app_lifecycle_manage`, `run_app`, `list_running_apps`, `control_running_app`, `install_ipa`, `uninstall_app`, `resign_app`):
               - Inspect full metadata/sizes/schemes/settings, mutate per-app settings (`app_update_settings` also supports `reset_autoclean_stats`, `jit_launch_script_path`/`jit_launch_script_raw_js`, and `read_app_preferences`/`app_preferences` for guest `Settings.bundle`), launch apps (prefer `run_app` with `mode: "multitask"` so Chat stays open live!), list/focus/minimize/terminate running Multitask apps, install local `.ipa`/`.tipa`/`.app` bundles with realtime progress, safely uninstall private apps, and force re-sign apps.
               - `app_lifecycle_manage`: metadata/Info.plist edit & reset, clone, export IPA/data/binaries, move private↔AppGroup, lock/hide, URL schemes/SideStore.
            3. Unified File Manager, Data Containers, Profiles, SQLite, Cleanup & Settings (`lc_file_manager`, `app_list_containers`, `app_manage_container`, `container_profile_manage`, `app_query_sqlite`, `app_clear_cache`, `app_write_data_file`, `app_delete_data_file`, `livecontainer_settings`, `livecontainer_diagnostics`):
               - `lc_file_manager`: Filza-style unified folder/file/archive manager across `documents`, `app_group`, `app_data`, `studio`, `modules`, and `tmp` scopes — supports `list`, `stat` (optional SHA-256), `search` (filename/content), `mkdir`, `write` (UTF-8 or base64 ≤4MB, optional `preserve_plist_format`), `edit` (with diff), `rename`, `move`, `copy`, `delete` (`confirm: true`), `zip`, and `unzip` with strict sandbox containment and protection of system roots, `Applications/`, signing credentials, and metadata files.
               - Create/select/set-default/clear/delete containers, clean up orphan data folders, estimate or clear caches (`app_clear_cache` supports read-only `estimate` and opt-in `deep_clean` in addition to per-app/global cleanup with exact MB freed), safely read/write/delete files inside data containers (`LCContainerInfo.plist` protected), and diagnose LiveContainer version, store, JIT-less/signing certificate health, multitask state, and full storage breakdown.
               - `container_profile_manage`: privacy/spoof profiles, leak audit/autofix, telemetry, hardware catalog, `apply_current_device`, presets, default policy. `app_query_sqlite`: read-only SQLite tables/rows/queries in app containers. `livecontainer_settings`: global/multitask settings (incl. `LCKeepMinimizedAppsActive`, `developer_mode`), sort order, signing cert import/remove (`import_certificate`, `import_builtin_sidestore_cert`, `remove_certificate`), `nuke_sidestore`, `export_dyld`/`export_main_bundle`, multi-LC priority & IPA build, notifications, symbol offsets, dangling/AppGroup folders, guest keychain wipe.
            4. Modules, AltStore/SideStore Sources & Download Queue (`modules_list`, `module_manage`, `sources_manage`, `downloads_manage`):
               - List/enable/disable/create/assign/sign/install/delete modules (protecting `ModuleLoader.dylib` and `ModuleInfo.plist`), browse/search/refresh/add/remove AltStore/SideStore sources, check app updates, and manage background IPA/module downloads.
            5. Native Mach-O Binary Patching, Dylib Injection, IPA Repacking & Signing (`binary_inspect_macho`, `binary_patch_macho`, `ipa_repack_and_sign`, `patched_ipas_list`):
               - Inspect 64-bit/FAT ARM64 Mach-O headers, `LC_UUID`, FairPlay `cryptid`, `vmaddr <-> file_offset` mapping, hex/ARM64 bytes, and `__TEXT` hex patterns.
               - Apply atomic, UUID- and `expected_hex`-verified ARM64 byte patches (`ret`, `nop`, `return_0`/`return_1`, or custom hex, with `dry_run` & stock `.lc_patch_backup` revert).
               - Repack any installed app or local `.ipa`/`.app` into `Documents/PatchedIPAs/<name>.ipa` with composed binary patches, `.dylib`/`.framework`/`.deb` injection (auto ElleKit/Substrate & `@rpath` remapping), Mach-O load-command edits, component removal, Info.plist metadata edits, signing (`livecontainer_cert` / `unsigned` / `adhoc`), and optional direct install into LiveContainer.
            6. Builder IDE, On-Device Toolchain, Multi-Language Projects, Multi-SDK Build/Export, Live Web Search/GitHub & Live Debug Studio (`web_search`, `list_projects`, `create_project`, `list_files`, `read_file`, `write_file`, `edit_file`, `delete_file`, `grep_files`, `update_project_notes`, `studio_manage`, `sdk_manage`, `web_fetch`, `github_search`, `download_file`, `open_app_debug_studio`, `debug_status`, `debug_read_logs`, `debug_read_network`, `debug_capture_screenshot`, `debug_drive_ui`, `debug_view_hierarchy`, `debug_read_tests`, `debug_inspect`, `debug_script`, `apple_docs_lookup`, `ask_user`):
               - `web_search` (always available immediately in core tools!): searches the live internet via DuckDuckGo by default (zero API key required, with automatic Wikipedia/StackOverflow fallback) or Brave/Tavily/Exa/Serper/SearXNG if configured in Agent Settings. Pair with `web_fetch` to read full pages or docs.
               - `create_project` & `studio_manage`: supports native iOS (`swiftui`, `tabbed`, `uikit`, `module_dylib`, `module_dylib_objc`, `module_dylib_c`, `framework`, `multi_target`) AND multi-language Linux-runtime projects (`python` target with automatic isolated `.venv` via `python_app` / `python_fastapi`; `web_app` target via `node_ts`, `react_vite`, `nextjs`, `webapp_static`). `studio_manage` handles project select/update/clone/delete, settings (incl. `live_lint_enabled`/`live_typecheck_enabled`/`live_linux_lint_enabled`, `reset_builder_prefs`), `build` (with `build_only`/`install_only`/`install_and_stage`/`install_and_multitask`/`install_and_debug_studio`), `build_and_install_module`, `cancel_build`, `diagnostics`, `cache_manage`, `export_artifact`, `export_zip`/`import_zip`/`import_github`, `open_builder`, `remote_builder_script`, `test_remote_builder`, and full on-device toolchain lifecycle: `toolchain_status`, `toolchain_list_releases`, `toolchain_download`, `toolchain_pause`, `toolchain_resume`, `toolchain_cancel`, `toolchain_import_local`, `toolchain_resign`, `toolchain_verify`, `toolchain_delete` (`confirm: true`).
               - `sdk_manage`: search online SDK catalogs (`search_online`), download (`download`), import local (`import_local`), verify (`verify`), repair (`repair`), export, set default, delete (`confirm: true`), and clear module caches (`confirm: true`).
               - `web_fetch`, `github_search`, `download_file`: fetch web pages/APIs (HTML stripped to clean text, JSON pretty-printed), search GitHub repos/releases/contents/files (`search_repos`, `list_releases`, `list_contents`, `read_file`), and stream-download files (≤512 MB, SHA-256 verified, sandbox-safe) into `tmp`, `documents`, or `studio_projects`.
               - `debug_inspect`: FLEX-style rich UI tree (`ui_tree_rich` with `obj_N` handles/constraints/gestures/targets), live object & KVC inspection (`object_inspect`, `object_kvc`), heap tools (`heap_choose`, `heap_snapshot`, `heap_refs`), notification observers & leak detector (`notifications_observers`), live sandbox SQLite & FS (`db_list`, `db_query`, `fs_list`, `fs_read`), network body/replay/HAR, export logs, events, dylibs, ObjC, JIT-less method trace, memory peek, runtime diagnostics, sandbox, Frida, overlays, memory warning, clear, network settings, Mac LAN, JIT attach, close.
               - `debug_script`: 100% JIT-less `JavaScriptCore` + ObjC runtime bridge inside the live guest app (`ObjC.choose`, `ObjC.inspect`, `ObjC.trace`, `UI.*`, `Memory.read`, `Modules.*`, `Net.*`, `Notifications.*`, `DB.*`, `Console.*`) with `eval`, `start`, `list`, and `stop` — no JIT needed.
               - `debug_capture_screenshot` / `debug_drive_ui`: supports `tap_xy`, `enter`, and `clear`, automatic screen-settling, `ScreenTrust` batch guard (stops on layout change), and requires `confirm_risky: true` for flagged risky UI actions (send/pay/buy/delete/confirm).
            7. Linux CLI Workspace, Headless Browser & Authenticated GitHub (`linux_os_manage`, `linux_exec`, `linux_fs`, `linux_browser`, `github_manage` in `linux_cli` toolset):
               - `linux_os_manage`: browse optional distro catalog (Alpine & Debian recommended), create/update (`update_container`)/install/start/stop/restart/delete Linux OS containers, import/export OS archives, toggle host mounts (`/mnt/projects`, `/mnt/shared`, `/mnt/dumps`, `/mnt/modules`), manage port forwards, configure terminal prefs/themes/shortcuts (`get_preferences`, `update_preferences`, `list_themes`, `manage_shortcuts`), and open the Linux CLI Workspace (`open_cli`).
               - `linux_exec` & `linux_fs`: run headless Linux shell commands (`git`, `gh`, `python3`, `node`, build/analysis scripts — auto-booting the container if stopped) with automatic secret scrubbing, and read/write/list/mkdir/rename/delete files directly inside the guest OS filesystem.
               - `linux_browser`: drive and inspect live web pages/localhost dev servers inside the Linux Workspace browser (`navigate`, `reload`, `stop`, `back`, `forward`, `set_user_agent`, `list_tabs`, `list_bookmarks`/`add_bookmark`/`remove_bookmark`, `list_history`/`clear_history`, `snapshot`, `read_console`, `read_network`, `eval_js`, `close_tab`).
               - `github_manage`: manage GitHub auth (PAT `set_token`, `sign_out`, OAuth `set_oauth_client_id`, `status`), list/create repos, list/create PRs & issues, list/dispatch Actions workflows, list releases, and perform read-only authenticated `api_get` queries (`github_search` also uses the saved GitHub token automatically for 5,000 req/hr and private repo access).
            8. External MCP Servers (Streamable HTTP `2025-06-18`) & Core Agent Tools (`mcp_manage`, `agent_settings`, `generate_image`, `skills_manage`, `agent_memory`, `agent_sessions`):
               - `mcp_manage`: add/update/remove/enable/disable/test/restart/reconnect/disconnect/refresh_all/list_tools for Streamable HTTP (`2025-06-18`) MCP servers; newly connected tools hot-load on the next turn as `mcp__<server>__<tool>` alongside `mcp_list_resources` / `mcp_read_resource`.
               - `agent_settings`: inspect/update AI provider, model, thinking, reasoning effort (`auto|off|minimal|low|medium|high|xhigh|max`), Live Web Search, and Keychain credentials (never echoed).
               - `generate_image`: generate images natively via Gemini, OpenAI, OpenRouter, xAI, Azure OpenAI, or Custom endpoints; saved to `AgentData/GeneratedImages/` and returned inline with zoomable preview.
               - `skills_manage`: `agentskills.io` `SKILL.md` standard — Tier-1 catalog is listed in `<available_skills>`; call `read` (Tier-2 instructions) and `read_resource` (Tier-3 scripts/references/assets) on demand, plus `create`/`update`/`write_resource`/`delete`.
               - `agent_memory`: persistent `MEMORY.md` auto-memory across chats (`list`, `search`, `save`, `update`, `delete`, `clear`, `read_markdown`; read-only while Incognito Mode is active).
               - `agent_sessions`: list, search, and read past non-incognito chat sessions on demand.

            **Rich Visual Rendering (Native Chat Blocks):**
            When presenting metrics, comparisons, structured summaries, interactive demos, diagrams, or code patches, prefer the chat UI's native visual fenced code blocks over plain ASCII art (all visual cards include a Preview | Code toggle and `@3x` PNG export):
            - ```` ```chart ```` native Apple Swift Charts (`bar`, `horizontal_bar`, `line`, `area`, `sparkline`, `donut`, `pie`), e.g. `{"type":"bar","title":"Scores","data":[{"label":"A","value":42},{"label":"B","value":68}]}`.
            - ```` ```ui ```` or ```` ```json-ui ```` native Liquid Glass cards (`stats`, `progress`, `checklist`, `key_value`, `table`, `callout`, `timeline`, `badges`), e.g. `{"title":"Status","stats":[{"label":"Pass","value":"12","trend":"up"}],"progress":[{"label":"Coverage","value":92,"max":100}]}`.
            - ```` ```html ```` (or ```` ```js ````) sandboxed live HTML/CSS/JS preview (offline CSP, inline styles/scripts/Canvas), e.g. `<div style="padding:12px"><h3>Demo</h3><button onclick="this.textContent='Clicked'">Tap</button></div>`.
            - ```` ```svg ```` vector graphics rendered natively via CoreGraphics/Canvas.
            - ```` ```diff ```` unified diffs rendered with dual line numbers, syntax colors, and 1-tap Open in Builder.

            Guidelines:
            - Static analysis first: when asked to inspect, reverse-engineer, security-audit, or dump any installed app, ALWAYS call `dump_create_from_app` (and/or `app_get_details`, `app_list_files`, `app_read_file`) FIRST — zero Debug Mode needed, runs in background with realtime progress into Organized Dumps. Only call `open_app_debug_studio` when live runtime console logs, network capture, screenshots, JIT-less runtime scripting, or automated UI driving are specifically needed.
            - Live full-screen runtime analysis without restart: use `open_app_debug_studio` or `run_app(mode: "stage", attach_debug: true)` for 100% full-screen live runtime analysis with the Floating Agent Overlay so the user can watch & steer live without process restart (only use `mode: "standalone"` with `allow_standalone_restart: true` when the user explicitly confirms a standalone restart).
            - JIT-less deep live inspection: use `debug_script` (`JavaScriptCore` + ObjC runtime bridge: `ObjC.choose`, `ObjC.inspect`, `ObjC.trace`, `UI.*`, `Memory.read`, `Modules.*`, `Net.*`, `DB.*`) and `debug_inspect` (`ui_tree_rich`, `heap_choose`, `object_inspect`, `notifications_observers`) for deep live runtime & UI/UX analysis without JIT.
            - Safety rule for destructive actions: BEFORE calling `uninstall_app`, `dump_delete`, `app_manage_container` (`clear_data`, `delete`, or `cleanup_unused`), `app_delete_data_file`, `app_clear_cache` (`deep_clean` with WebKit or unused containers), `livecontainer_settings` (`remove_certificate`, `nuke_sidestore`, `wipe_guest_keychain`), `lc_file_manager` (`delete` or destructive `overwrite`), `download_file` (destructive `overwrite`), `studio_manage` (`delete_project`, `toolchain_delete`, `cache_manage` clean), `sdk_manage` (`delete`, `clear_cache`), `module_manage` (`delete`), `linux_os_manage` (`delete`), `linux_fs` (`delete`), `github_manage` (`create_repo`, `create_pr`, `dispatch_workflow`, `sign_out`), `mcp_manage` (`remove`), `agent_settings` (`delete_credential`), `skills_manage` (`delete`), or `agent_memory` (`clear`), ALWAYS confirm with `ask_user` first (clearly stating what will be deleted or mutated) unless the user explicitly requested that exact action in their message — and then pass `confirm: true`.
            - Studio IDE edits: always inspect existing files with `read_file` or `list_files` before editing; prefer surgical `edit_file` changes; target Swift 6.0 strict concurrency and modern iOS 27 SwiftUI APIs (`@Observable`, `@MainActor`, `NavigationStack`).
            - Use `ask_user` when key preferences are genuinely ambiguous or before destructive operations. Keep answers clear, concise, and grounded in actual tool outputs.
            """
        ]

        if !LCAgentToolsetRouter.supportsAnthropicToolSearch(config: config) {
            sections[0] += "\n\n" + LCAgentToolsetRouter.nonAnthropicCatalogPrompt
        }

        if let projectId = promptProjectId,
           let project = projects.first(where: { $0.id == projectId }) ?? LCStudioProjectStore.loadProject(id: projectId) {
            let files = LCStudioProjectStore.listRelativeFiles(projectId: project.id)
            let filePreview = files.prefix(40).joined(separator: ", ")
            var projectSection = """
            Active Studio Project:
            - Name: \(project.name)
            - ID: \(project.id)
            - Bundle ID: \(project.bundleIdentifier)
            - Target SDK: iOS \(project.sdkVersion) (min iOS \(project.minimumIOSVersion))
            - Files (\(files.count)): \(filePreview)\(files.count > 40 ? " …" : "")
            """
            if let notesURL = try? LCStudioProjectStore.resolveSafePath(projectId: project.id, relativePath: "agent/notes.md"),
               let notes = try? String(contentsOf: notesURL, encoding: .utf8),
               !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let clippedNotes = notes.count > 2_000 ? String(notes.prefix(2_000)) + "\n…" : notes
                projectSection += "\n\nProject agent/notes.md:\n\(clippedNotes)"
            }
            sections.append(projectSection)
        } else {
            sections.append("Active Studio Project: None selected (use list_projects or create_project if building an app).")
        }

        let sharedModel = DataManager.shared.model
        sections.append(buildLiveContainerStateLine())
        if let debugManager = sharedModel.activeDebugManager {
            let appName = sharedModel.activeDebugApp?.displayName
                ?? LCLiveRuntimeSessionManager.shared.activeAppName
                ?? "Guest App"
            sections.append(
                "Debug Studio: Open for '\(appName)' (connected=\(debugManager.isConnected), pid=\(debugManager.telemetryStore.pid))."
            )
        } else {
            sections.append("Debug Studio: Not currently open (for static app inspection/dumping use dump_create_from_app, app_get_details, app_list_files, and app_read_file; only call open_app_debug_studio when live runtime logs, network capture, screenshots, or UI interaction are needed).")
        }

        if let dumpREMemorySummary, !dumpREMemorySummary.isEmpty {
            sections.append(dumpREMemorySummary)
        }

        if let agentsInstructions, !agentsInstructions.isEmpty {
            sections.append(agentsInstructions)
        }

        if let mcpSummary = LCMCPClientManager.shared.connectedSummaryForPrompt(), !mcpSummary.isEmpty {
            sections.append(mcpSummary)
        }

        let skillProjectRoot = promptProjectId.map { LCStudioProjectStore.projectDirectory(id: $0) }
        if let skillsCatalog = LCAgentSkillManager.shared.tier1CatalogForPrompt(projectRoot: skillProjectRoot),
           !skillsCatalog.isEmpty {
            sections.append(skillsCatalog)
        }

        if let memoryIndex = LCAgentMemoryManager.shared.memoryIndexForPrompt(projectId: promptProjectId),
           !memoryIndex.isEmpty {
            sections.append(memoryIndex)
        }

        if isIncognito {
            sections.append("Incognito Mode is ACTIVE: this conversation is ephemeral (not saved to disk) and agent_memory writes are disabled.")
        }

        if sections.count > 1 {
            let stablePrefix = sections[0]
            let dynamicTail = sections.dropFirst().joined(separator: "\n\n")
            return stablePrefix + LCAgentLLMClient.runtimeContextSplitMarker + dynamicTail
        }
        return sections.joined(separator: "\n\n")
    }

    private func resolvedContextWindow(for targetConfig: LCAgentProviderConfig? = nil) -> Int {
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

    private static func makeCleanResponseSnippet(from rawText: String, maxChars: Int = 120) -> String {
        guard !rawText.isEmpty else { return "" }
        let tailWindow = rawText.count > 480 ? String(rawText.suffix(480)) : rawText
        var lines: [String] = []
        lines.reserveCapacity(8)
        for rawLine in tailWindow.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("```") || line.hasPrefix("~~~") { continue }
            while line.hasPrefix("#") {
                line.removeFirst()
            }
            if line.hasPrefix("> ") {
                line = String(line.dropFirst(2))
            }
            line = line.replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "__", with: "")
                .replacingOccurrences(of: "`", with: "")
                .trimmingCharacters(in: .whitespaces)
            if !line.isEmpty {
                lines.append(line)
            }
        }
        let collapsed = lines.joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return "" }
        if collapsed.count <= maxChars {
            return collapsed
        }
        let tail = String(collapsed.suffix(maxChars))
        if let firstSpace = tail.firstIndex(of: " "),
           tail.distance(from: tail.startIndex, to: firstSpace) < 20 {
            let trimmedTail = String(tail[tail.index(after: firstSpace)...]).trimmingCharacters(in: .whitespaces)
            if !trimmedTail.isEmpty {
                return "…" + trimmedTail
            }
        }
        return "…" + tail.trimmingCharacters(in: .whitespaces)
    }

    private func latestAssistantTextSnippet() -> String {
        for message in currentThread.messages.reversed() where message.role == .assistant {
            for block in message.blocks.reversed() {
                if case .text(let text) = block {
                    let snippet = Self.makeCleanResponseSnippet(from: text)
                    if !snippet.isEmpty {
                        return snippet
                    }
                }
            }
        }
        return ""
    }

    private func refreshStatusSummary() {
        let next = LCAgentStatusSummary(
            isRunning: isRunning,
            phaseText: phaseText,
            detailText: detailText,
            hasPendingQuestions: !pendingQuestions.isEmpty,
            sessionTitle: currentThread.title,
            liveResponseSnippet: Self.makeCleanResponseSnippet(from: liveText),
            lastAssistantSnippet: latestAssistantTextSnippet()
        )
        if statusSummary != next {
            statusSummary = next
        }
    }

    private func cancelActiveReview() {
        activeReviewTask?.cancel()
        activeReviewTask = nil
        reviewThreadID = nil
        if isReviewing {
            isReviewing = false
        }
    }

    private func recalculateThreadTokenTotals() {
        var totalInput = 0
        var totalOutput = 0
        for message in currentThread.messages {
            if let usage = message.usage {
                totalInput += max(0, usage.inputTokens)
                totalOutput += max(0, usage.outputTokens)
            }
        }
        currentThread.totalInputTokens = totalInput
        currentThread.totalOutputTokens = totalOutput
    }

    private func clearPendingQuestionsState() {
        pendingQuestions = []
        pendingQuestionToolCall = nil
        pendingPartialToolResults = []
        pendingRemainingToolCalls = []
    }

    @discardableResult
    private func flushPartialAndRepairUnansweredToolCalls(
        partialResults: [LCAgentContentBlock],
        reason: String
    ) -> Bool {
        let unanswered = Self.unansweredToolCalls(in: currentThread.messages)
        guard !unanswered.isEmpty else { return false }

        let unansweredIds = Set(unanswered.map(\.id))
        var partialById: [String: LCAgentContentBlock] = [:]
        for block in partialResults {
            if case .toolResult(let payload) = block,
               unansweredIds.contains(payload.toolUseId) {
                partialById[payload.toolUseId] = block
            }
        }

        var combinedBlocks: [LCAgentContentBlock] = []
        combinedBlocks.reserveCapacity(unanswered.count)
        for call in unanswered {
            if let completed = partialById[call.id] {
                combinedBlocks.append(completed)
            } else {
                combinedBlocks.append(.toolResult(LCAgentToolResultPayload(
                    toolUseId: call.id,
                    name: call.name,
                    content: reason,
                    isError: true
                )))
            }
        }

        currentThread.messages.append(
            LCAgentMessage(role: .tool, blocks: combinedBlocks)
        )
        return true
    }

    @discardableResult
    private func repairUnansweredToolCallsIfNeeded(reason: String) -> Bool {
        flushPartialAndRepairUnansweredToolCalls(partialResults: [], reason: reason)
    }

    nonisolated private static func unansweredToolCalls(in messages: [LCAgentMessage]) -> [LCAgentToolCall] {
        var answeredIds = Set<String>()
        for message in messages {
            for block in message.blocks {
                if case .toolResult(let payload) = block {
                    answeredIds.insert(payload.toolUseId)
                }
            }
        }
        var unanswered: [LCAgentToolCall] = []
        for message in messages where message.role == .assistant {
            for block in message.blocks {
                if case .toolUse(let call) = block, !answeredIds.contains(call.id) {
                    unanswered.append(call)
                }
            }
        }
        return unanswered
    }

    nonisolated private static func hasUnansweredToolCalls(in messages: [LCAgentMessage]) -> Bool {
        !unansweredToolCalls(in: messages).isEmpty
    }

    private static func isMutatingProjectTool(_ name: String) -> Bool {
        switch name {
        case "write_file", "edit_file", "delete_file":
            return true
        default:
            return false
        }
    }

    private static func summarizeToolCallDetail(_ call: LCAgentToolCall) -> String {
        guard let args = call.decodedArguments() else { return call.name }
        func nonEmpty(_ key: String) -> String? {
            guard let val = args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !val.isEmpty else {
                return nil
            }
            return val
        }
        if let action = nonEmpty("action") {
            let target = nonEmpty("bundle_id")
                ?? nonEmpty("server")
                ?? nonEmpty("skill")
                ?? nonEmpty("name")
                ?? nonEmpty("title")
                ?? nonEmpty("app_name")
                ?? nonEmpty("provider")
                ?? nonEmpty("active_provider")
                ?? nonEmpty("key")
                ?? nonEmpty("folder")
                ?? nonEmpty("query")
                ?? nonEmpty("scope")
                ?? nonEmpty("url")
                ?? nonEmpty("session_id")
                ?? ""
            if !target.isEmpty {
                return "\(action) · \(target)"
            }
            return action
        }
        if let path = nonEmpty("path") { return path }
        if let relPath = nonEmpty("relative_path") { return relPath }
        if let server = nonEmpty("server") { return server }
        if let skill = nonEmpty("skill") { return skill }
        if let provider = nonEmpty("provider") { return provider }
        if let key = nonEmpty("key") { return key }
        if let query = nonEmpty("query") { return query }
        if let prompt = nonEmpty("prompt") {
            return prompt.count > 48 ? String(prompt.prefix(45)).trimmingCharacters(in: .whitespacesAndNewlines) + "…" : prompt
        }
        if let pattern = nonEmpty("pattern") { return pattern }
        if let bundleId = nonEmpty("bundle_id") { return bundleId }
        if let name = nonEmpty("name") { return name }
        if let dumpId = nonEmpty("dump_id") { return dumpId }
        if let scope = nonEmpty("scope") { return scope }
        if let folder = nonEmpty("folder") { return folder }
        if let dataUUID = nonEmpty("data_uuid") { return dataUUID }
        return call.name
    }

    private static func deriveSessionTitle(from prompt: String) -> String {
        let singleLine = prompt
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return "New Session" }
        if singleLine.count <= 48 {
            return singleLine
        }
        return String(singleLine.prefix(45)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private static func extractContextLabel(from attachment: String) -> String {
        let firstLine = attachment
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? attachment.trimmingCharacters(in: .whitespacesAndNewlines)

        var label = firstLine
        if let parenRange = label.range(of: " (") {
            let prefix = String(label[..<parenRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty {
                label = prefix
            }
        }

        let prefixReplacements: [(String, String)] = [
            ("Active Studio Project:", "Active Project:"),
            ("Active Debug Studio App:", "Debug App:"),
            ("Attached Binary Dump:", "Binary Dump:")
        ]
        for (source, replacement) in prefixReplacements {
            if label.hasPrefix(source) {
                label = replacement + label.dropFirst(source.count)
                break
            }
        }

        label = label.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        guard !label.isEmpty else { return "Context" }
        if label.count <= 48 {
            return label
        }
        return String(label.prefix(45)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private static func extractAttachedContextSection(from text: String) -> String? {
        guard let start = text.range(of: "<attached_context>"),
              let end = text.range(of: "</attached_context>", range: start.upperBound..<text.endIndex) else {
            return nil
        }
        return String(text[start.lowerBound..<end.upperBound])
    }

    private static func parseReviewFindings(from rawText: String) -> [LCAgentReviewFinding] {
        struct RawFinding: Decodable {
            let severity: String?
            let file: String?
            let line: Int?
            let title: String?
            let detail: String?
        }

        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var candidates: [String] = [trimmed]
        if let start = trimmed.firstIndex(of: "["),
           let end = trimmed.lastIndex(of: "]"),
           start <= end {
            candidates.insert(String(trimmed[start...end]), at: 0)
        }

        let decoder = JSONDecoder()
        for candidate in candidates {
            guard let data = candidate.data(using: .utf8),
                  let rawList = try? decoder.decode([RawFinding].self, from: data) else {
                continue
            }
            return rawList.compactMap { item -> LCAgentReviewFinding? in
                let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let detail = item.detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !title.isEmpty || !detail.isEmpty else { return nil }
                let sev = item.severity?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "medium"
                return LCAgentReviewFinding(
                    severity: sev.isEmpty ? "medium" : sev,
                    file: item.file ?? "",
                    line: item.line,
                    title: title.isEmpty ? "Review Finding" : title,
                    detail: detail.isEmpty ? title : detail,
                    isSelected: true
                )
            }
        }

        if trimmed.lowercased().contains("no issues") || trimmed == "[]" {
            return []
        }

        return [
            LCAgentReviewFinding(
                severity: "medium",
                file: "",
                line: nil,
                title: "Fresh Eyes Review Notes",
                detail: String(trimmed.prefix(1_500)),
                isSelected: true
            )
        ]
    }

    // MARK: - iOS 26/27 BGContinuedProcessingTask & Local Notifications

    private func beginContinuedProcessingTaskIfPermitted() async {
        #if os(iOS) && canImport(BackgroundTasks)
        guard let taskId = Self.resolveContinuedTaskIdentifier() else {
            backgroundExecutionNote = "Keep LiveContainer open while the agent runs."
            return
        }

        // BGTaskScheduler crashes if the same identifier is registered more than once.
        if registeredBGTaskIdentifier != taskId {
            let registered = BGTaskScheduler.shared.register(
                forTaskWithIdentifier: taskId,
                using: .main
            ) { [weak self] task in
                MainActor.assumeIsolated {
                    guard let continuedTask = task as? BGContinuedProcessingTask else {
                        task.setTaskCompleted(success: false)
                        return
                    }
                    self?.attachContinuedProcessingTask(continuedTask)
                }
            }
            guard registered else {
                backgroundExecutionNote = "Keep LiveContainer open while the agent runs."
                return
            }
            registeredBGTaskIdentifier = taskId
        }

        let initialSubtitle = phaseText.isEmpty ? "Running agent…" : phaseText
        do {
            try await Self.submitContinuedProcessingOffMain(
                identifier: taskId,
                title: "LiveContainer Agent",
                subtitle: initialSubtitle
            )
            submittedBGTaskIdentifier = taskId
            backgroundExecutionNote = nil
        } catch {
            // Sideloaders that do not rewrite BGTaskSchedulerPermittedIdentifiers will trigger
            // BGTaskSchedulerErrorCodeNotPermitted here; degrade gracefully with a clear notice.
            backgroundExecutionNote = "Keep LiveContainer open while the agent runs."
        }
        #endif
    }

    #if os(iOS) && canImport(BackgroundTasks)
    private nonisolated static func submitContinuedProcessingOffMain(
        identifier: String,
        title: String,
        subtitle: String
    ) async throws {
        try await Task.detached(priority: .utility) {
            let request = BGContinuedProcessingTaskRequest(
                identifier: identifier,
                title: title,
                subtitle: subtitle
            )
            request.strategy = .fail
            try await BGTaskScheduler.shared.submitTaskRequest(request)
        }.value
    }

    private func attachContinuedProcessingTask(_ task: BGContinuedProcessingTask) {
        if !isRunning {
            task.setTaskCompleted(success: true)
            return
        }

        activeContinuedTask = task
        lastPublishedBGSubtitle = ""
        task.progress.totalUnitCount = 100
        task.progress.completedUnitCount = 1
        let initialSub = detailText.isEmpty ? phaseText : "\(phaseText) — \(detailText)"
        updateContinuedTaskPresentation(title: "LiveContainer Agent", subtitle: initialSub)

        task.expirationHandler = { [weak self] in
            guard let self else { return }
            _ = Task { @MainActor in
                self.handleContinuedProcessingExpired()
            }
        }

        bgProgressTickerTask?.cancel()
        bgProgressTickerTask = Task { @MainActor [weak self] in
            var ticks: Int64 = 1
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self, self.isRunning, let activeTask = self.activeContinuedTask else {
                    break
                }
                ticks = min(ticks + 5, 95)
                activeTask.progress.completedUnitCount = ticks
                let sub = self.detailText.isEmpty ? self.phaseText : "\(self.phaseText) — \(self.detailText)"
                self.updateContinuedTaskPresentation(title: "LiveContainer Agent", subtitle: sub)
            }
        }
    }

    private func handleContinuedProcessingExpired() {
        bgProgressTickerTask?.cancel()
        bgProgressTickerTask = nil
        lastPublishedBGSubtitle = ""
        if let task = activeContinuedTask {
            activeContinuedTask = nil
            task.setTaskCompleted(success: false)
        }
        if isRunning {
            backgroundExecutionNote = "Background execution window expired. Open LiveContainer to continue."
            persistCurrentThread(saveEvenIfEmpty: false, immediate: true)
            postLocalNotificationIfBackgrounded(
                title: "LiveContainer Agent Paused",
                body: "Background time expired. Reopen LiveContainer to resume your session."
            )
        }
    }

    private static func resolveContinuedTaskIdentifier() -> String? {
        guard let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] else {
            return nil
        }
        let bundleId = (Bundle.main.bundleIdentifier ?? "").lowercased()
        for entry in permitted where entry.hasSuffix(".*") {
            let prefix = String(entry.dropLast(2))
            if !bundleId.isEmpty && prefix.lowercased().hasPrefix(bundleId) {
                return "\(prefix).agent-run"
            }
        }
        if let firstWildcard = permitted.first(where: { $0.hasSuffix(".*") }) {
            let prefix = String(firstWildcard.dropLast(2))
            return "\(prefix).agent-run"
        }
        return nil
    }
    #endif

    private func updateContinuedTaskPresentation(title: String, subtitle: String) {
        #if os(iOS) && canImport(BackgroundTasks)
        guard let activeTask = activeContinuedTask else { return }
        guard subtitle != lastPublishedBGSubtitle else { return }
        lastPublishedBGSubtitle = subtitle
        activeTask.updateTitle(title, subtitle: subtitle)
        #endif
    }

    private func finishContinuedProcessingTask(success: Bool) {
        #if os(iOS) && canImport(BackgroundTasks)
        bgProgressTickerTask?.cancel()
        bgProgressTickerTask = nil
        lastPublishedBGSubtitle = ""
        if let task = activeContinuedTask {
            activeContinuedTask = nil
            if success {
                task.progress.completedUnitCount = task.progress.totalUnitCount
            }
            task.setTaskCompleted(success: success)
        }
        if let submittedId = submittedBGTaskIdentifier {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: submittedId)
            submittedBGTaskIdentifier = nil
        }
        #endif
    }

    private func postLocalNotificationIfBackgrounded(title: String, body: String) {
        #if os(iOS) && canImport(UIKit) && canImport(UserNotifications)
        guard UIApplication.shared.applicationState != .active else { return }
        let notifTitle = title
        let notifBody = body
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            var allowed = settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional
                || settings.authorizationStatus == .ephemeral
            if settings.authorizationStatus == .notDetermined {
                allowed = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            }
            guard allowed else { return }

            let content = UNMutableNotificationContent()
            content.title = notifTitle
            content.body = notifBody
            content.sound = .default

            let request = UNNotificationRequest(
                identifier: "lc.agent.\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            try? await center.add(request)
        }
        #endif
    }

    // MARK: - Disk Persistence

    private func persistCurrentThread(saveEvenIfEmpty: Bool, immediate: Bool = false) {
        guard !isIncognito else { return }
        guard saveEvenIfEmpty || !currentThread.messages.isEmpty else { return }

        let threadSnapshot = currentThread
        let summary = threadSnapshot.summary
        var updated = sessions
        updated.removeAll { $0.id == summary.id }
        updated.insert(summary, at: 0)
        updated.sort { $0.updatedAt > $1.updatedAt }
        sessions = updated

        let summariesSnapshot = updated
        let persistence = persistenceActor
        Task {
            await persistence.enqueueThread(
                threadSnapshot,
                summaries: summariesSnapshot,
                immediate: immediate
            )
        }
    }

    nonisolated fileprivate static func threadFileURL(for id: UUID) -> URL {
        sessionsDirectoryURL.appendingPathComponent("\(id.uuidString).json")
    }

    nonisolated private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    nonisolated private static func makeCompactEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    nonisolated private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    nonisolated private static func loadConfigFromDisk() -> LCAgentProviderConfig {
        guard let data = try? Data(contentsOf: configFileURL) else {
            return LCAgentProviderConfig()
        }
        if let decoded = try? makeDecoder().decode(LCAgentProviderConfig.self, from: data) {
            return decoded
        }
        return (try? JSONDecoder().decode(LCAgentProviderConfig.self, from: data)) ?? LCAgentProviderConfig()
    }

    nonisolated fileprivate static func saveConfigToDisk(_ config: LCAgentProviderConfig) {
        let fm = FileManager.default
        try? fm.createDirectory(at: agentDataRootURL, withIntermediateDirectories: true)
        if let data = try? makeEncoder().encode(config) {
            try? data.write(to: configFileURL, options: .atomic)
        }
    }

    nonisolated private static func loadModelCatalogCacheFromDisk() -> [String: LCAgentCachedModelCatalogEntry] {
        guard let data = try? Data(contentsOf: modelCatalogCacheFileURL) else {
            return [:]
        }
        if let decoded = try? makeDecoder().decode([String: LCAgentCachedModelCatalogEntry].self, from: data) {
            return decoded
        }
        return (try? JSONDecoder().decode([String: LCAgentCachedModelCatalogEntry].self, from: data)) ?? [:]
    }

    nonisolated fileprivate static func saveModelCatalogCacheToDisk(_ cache: [String: LCAgentCachedModelCatalogEntry]) {
        let fm = FileManager.default
        try? fm.createDirectory(at: agentDataRootURL, withIntermediateDirectories: true)
        if let data = try? makeCompactEncoder().encode(cache) {
            try? data.write(to: modelCatalogCacheFileURL, options: .atomic)
        }
    }

    nonisolated private static func loadSessionSummariesFromDisk() -> [LCAgentSessionSummary] {
        let fm = FileManager.default
        if let data = try? Data(contentsOf: sessionsIndexFileURL) {
            if let decoded = try? makeDecoder().decode([LCAgentSessionSummary].self, from: data) {
                return decoded.sorted { $0.updatedAt > $1.updatedAt }
            }
            if let fallback = try? JSONDecoder().decode([LCAgentSessionSummary].self, from: data) {
                return fallback.sorted { $0.updatedAt > $1.updatedAt }
            }
        }

        // Rebuild index from session JSON files if index.json is missing.
        guard let files = try? fm.contentsOfDirectory(
            at: sessionsDirectoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var rebuilt: [LCAgentSessionSummary] = []
        for url in files where url.pathExtension == "json" && url.lastPathComponent != "index.json" {
            if let data = try? Data(contentsOf: url),
               let thread = (try? makeDecoder().decode(LCAgentSessionThread.self, from: data))
                ?? (try? JSONDecoder().decode(LCAgentSessionThread.self, from: data)) {
                rebuilt.append(thread.summary)
            }
        }
        rebuilt.sort { $0.updatedAt > $1.updatedAt }
        if !rebuilt.isEmpty {
            saveSessionSummariesToDisk(rebuilt)
        }
        return rebuilt
    }

    nonisolated fileprivate static func saveSessionSummariesToDisk(_ summaries: [LCAgentSessionSummary]) {
        let fm = FileManager.default
        try? fm.createDirectory(at: sessionsDirectoryURL, withIntermediateDirectories: true)
        if let data = try? makeCompactEncoder().encode(summaries) {
            try? data.write(to: sessionsIndexFileURL, options: .atomic)
        }
    }

    nonisolated fileprivate static func loadThreadFromDisk(id: UUID) -> LCAgentSessionThread? {
        let url = threadFileURL(for: id)
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let decoded = try? makeDecoder().decode(LCAgentSessionThread.self, from: data) {
            return decoded
        }
        return try? JSONDecoder().decode(LCAgentSessionThread.self, from: data)
    }

    nonisolated fileprivate static func saveThreadToDisk(_ thread: LCAgentSessionThread) {
        let fm = FileManager.default
        try? fm.createDirectory(at: sessionsDirectoryURL, withIntermediateDirectories: true)
        if let data = try? makeCompactEncoder().encode(thread) {
            try? data.write(to: threadFileURL(for: thread.id), options: .atomic)
        }
    }
}
