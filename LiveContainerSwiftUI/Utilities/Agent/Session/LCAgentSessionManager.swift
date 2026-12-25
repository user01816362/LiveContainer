//
//  LCAgentSessionManager.swift
//  LiveContainerSwiftUI
//
//  MainActor Observable orchestrator for LiveContainer's on-device AI Agent:
//  core state storage, initialization, and lazy off-main hydration lifecycle.
//

import Foundation
import Observation

#if canImport(BackgroundTasks)
import BackgroundTasks
#endif

#if canImport(UIKit)
import UIKit
#endif

struct LCAgentCachedModelCatalogEntry: Codable, Equatable, Sendable {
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

@MainActor
@Observable
final class LCAgentSessionManager {
    static let shared = LCAgentSessionManager()

    // MARK: - Observed Public State

    var config: LCAgentProviderConfig
    var sessions: [LCAgentSessionSummary] = []
    var currentThread: LCAgentSessionThread
    var isIncognito: Bool = false
    var projects: [LCStudioProjectInfo] = []
    var activeProjectId: String?

    var isRunning = false
    var runStartedAt: Date? = nil
    var currentTurnIndex: Int = 0
    var lastErrorKind: LCAgentErrorKind? = nil
    var phaseText = "Ready"
    var detailText = ""
    var liveText = ""
    var liveThinking = ""
    var liveWritePreview: LCAgentLiveWritePreview? = nil

    var queuedSteers: [LCAgentQueuedSteer] = []
    var pendingQuestions: [LCAgentQuestion] = []
    var reviewFindings: [LCAgentReviewFinding] = []
    var isReviewing = false

    var availableModels: [LCAgentModelOption] = []
    var isUsingFallbackModels = true
    var modelFetchError: String? = nil
    var lastModelsFetchedAt: Date? = nil
    var isLoadingModels = false
    var hasConfiguredCredentials: Bool = false
    var credentialsRevision: Int = 0
    var providerCredentialsMap: [LCAgentProviderKind: Bool] = [:]
    var backgroundExecutionNote: String? = nil
    var hasCompletedInitialLoad: Bool = false

    var buildBridge: (any LCAgentBuildBridge)? = nil

    /// Cached Equatable summary updated only when status fields actually change so
    /// tab bar / status accessory observers avoid unnecessary SwiftUI invalidations.
    var statusSummary: LCAgentStatusSummary = .idle

    // MARK: - Internal Engine State (Non-Observed)

    /// 0 on a chat the user opened. A child session is never shown, so this stays 0
    /// for the visible thread; the cap is enforced by not giving a child the tool.
    @ObservationIgnored var subagentDepth: Int = 0
    @ObservationIgnored var subagentChildren: [String: LCAgentSubagentKind] = [:]
    @ObservationIgnored var deliveredSubagentResults: Set<UUID> = []

    @ObservationIgnored var activeRunTask: Task<Void, Never>? = nil
    @ObservationIgnored var activeRunProjectId: String? = nil
    @ObservationIgnored var activeTurnUserMessageID: UUID? = nil
    @ObservationIgnored var activeRunCheckpointID: UUID? = nil
    @ObservationIgnored var activeRunEffectiveConfig: LCAgentProviderConfig? = nil
    @ObservationIgnored var pendingRegenerationAnchorID: UUID? = nil
    @ObservationIgnored var preIncognitoSessionId: UUID? = nil
    @ObservationIgnored var activeReviewTask: Task<Void, Never>? = nil
    @ObservationIgnored var reviewThreadID: UUID? = nil
    @ObservationIgnored var pendingQuestionToolCall: LCAgentToolCall? = nil
    @ObservationIgnored var pendingPartialToolResults: [LCAgentContentBlock] = []
    @ObservationIgnored var pendingRemainingToolCalls: [LCAgentToolCall] = []
    @ObservationIgnored var didAutoCheckpointThisRun = false
    @ObservationIgnored var modelsFetchTask: Task<Void, Never>? = nil
    @ObservationIgnored var modelsFetchGeneration: Int = 0
    @ObservationIgnored var modelCatalogCache: [String: LCAgentCachedModelCatalogEntry] = [:]

    // Lazy startup hydration & off-main persistence coordination
    @ObservationIgnored private var hasStartedInitialLoad = false
    @ObservationIgnored var initialLoadTask: Task<Void, Never>? = nil
    @ObservationIgnored var reloadGeneration: Int = 0
    @ObservationIgnored var sessionSwitchGeneration: Int = 0
    @ObservationIgnored var credentialsRefreshGeneration: Int = 0
    @ObservationIgnored var didMutateConfigBeforeLoad = false
    @ObservationIgnored var didMutateSessionBeforeLoad = false
    @ObservationIgnored var didMutateProjectBeforeLoad = false
    @ObservationIgnored let persistenceActor = LCAgentDiskPersistenceActor()
    @ObservationIgnored private var backgroundObserverTask: Task<Void, Never>? = nil

    // Streaming delta coalescing (~60 ms)
    @ObservationIgnored var pendingTextDelta = ""
    @ObservationIgnored var pendingThinkingDelta = ""
    @ObservationIgnored var lastLiveFlushUptime: UInt64 = 0
    @ObservationIgnored var liveFlushTimerTask: Task<Void, Never>? = nil

    #if os(iOS) && canImport(BackgroundTasks)
    @ObservationIgnored var registeredBGTaskIdentifier: String? = nil
    @ObservationIgnored var submittedBGTaskIdentifier: String? = nil
    @ObservationIgnored var activeContinuedTask: BGContinuedProcessingTask? = nil
    @ObservationIgnored var bgProgressTickerTask: Task<Void, Never>? = nil
    @ObservationIgnored var lastPublishedBGSubtitle: String = ""
    #endif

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
}
