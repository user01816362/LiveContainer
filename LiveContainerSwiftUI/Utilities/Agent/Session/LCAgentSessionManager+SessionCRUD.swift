//
//  LCAgentSessionManager+SessionCRUD.swift
//  LiveContainerSwiftUI
//
//  Session thread CRUD, incognito mode, session forking, turn deletion, and Studio project management.
//

import Foundation

extension LCAgentSessionManager {
    // MARK: - Session Management & Incognito Mode

    var activeProjectInfo: LCStudioProjectInfo? {
        let targetId = isRunning ? (activeRunProjectId ?? activeProjectId) : activeProjectId
        guard let targetId, !targetId.isEmpty else { return nil }
        return projects.first(where: { $0.id == targetId }) ?? LCStudioProjectStore.loadProject(id: targetId)
    }

    var activeProjectRootURL: URL? {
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
        discardSubagents()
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
        discardSubagents()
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

        discardSubagents()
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

        discardSubagents()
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
            discardSubagents()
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

    // MARK: - Turn Management Actions

    var uniqueEditedFileCount: Int {
        Set(currentThread.fileChanges.map(\.filePath)).count
    }

    func fileChanges(forTurnUserMessageID anchorUserMessageID: UUID) -> [LCAgentFileChangeSummary] {
        currentThread.fileChanges.filter { $0.turnUserMessageID == anchorUserMessageID }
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
        discardSubagents()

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
}
