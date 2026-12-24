//
//  LCAgentSessionManager+ExecutionLoop.swift
//  LiveContainerSwiftUI
//
//  Streaming token coalescing (~60 ms) and the core multi-turn agent tool-calling execution loop.
//

import Foundation

extension LCAgentSessionManager {
    private static let liveStreamingCoalesceIntervalNs: UInt64 = 60_000_000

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

    func resetLiveStreamingBuffers() {
        liveFlushTimerTask?.cancel()
        liveFlushTimerTask = nil
        pendingTextDelta.removeAll(keepingCapacity: false)
        pendingThinkingDelta.removeAll(keepingCapacity: false)
        lastLiveFlushUptime = 0
    }

    // MARK: - Core Agent Execution Loop

    func startAgentLoop(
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

            // 0 means unlimited (bounded by provider errors, context compaction,
            // and the user's Interrupt button rather than an arbitrary step count).
            let configuredMaxTurns = max(0, runConfig.maxTurns)
            let hasTurnLimit = configuredMaxTurns > 0
            let maxTurns = hasTurnLimit ? configuredMaxTurns : Int.max
            var consecutiveEmptyReplies = 0
            var lastToolBatchSignature: String?
            var repeatedToolBatchCount = 0
            var loopGuardInjections = 0
            var finishedByModel = false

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

                let isLastBudgetTurn = hasTurnLimit && turnIndex == maxTurns
                let remainingTurns = hasTurnLimit ? maxTurns - turnIndex : Int.max
                if hasTurnLimit && (remainingTurns == 3 || remainingTurns == 2) {
                    currentThread.messages.append(
                        LCAgentMessage(
                            role: .user,
                            blocks: [.text("[Budget notice] Approximately \(remainingTurns) step(s) remain in this run. Wrap up now: summarize what you did, what is left, and what to do next. Do not start new large tasks.")]
                        )
                    )
                    currentThread.updatedAt = Date()
                    persistCurrentThread(saveEvenIfEmpty: true)
                } else if isLastBudgetTurn {
                    currentThread.messages.append(
                        LCAgentMessage(
                            role: .user,
                            blocks: [.text("[System] This is your last step: tools are disabled. Reply with what you did, what's left, and what to do next.")]
                        )
                    )
                    currentThread.updatedAt = Date()
                    persistCurrentThread(saveEvenIfEmpty: true)
                }

                let systemPrompt = buildSystemPrompt(
                    compactForOnDevice: isAppleOnDevice,
                    dumpREMemorySummary: dumpREMemorySummary,
                    agentsInstructions: agentsInstructions
                ) + "\n\n\(runConfig.agentMode.systemDirective)"
                let dynamicMCPTools = LCMCPClientManager.shared.activeToolDefinitions()
                let combinedTools = LCAgentToolRegistry.allDefinitions + dynamicMCPTools
                let toolsToSend = isLastBudgetTurn ? [] : LCAgentToolsetRouter.selectToolsForTurn(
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
                let fallbackToolsToSend: [LCAgentToolDefinition]? = isLastBudgetTurn ? [] : fallbackConfig.map { fbConfig in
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
                    finishedByModel = true
                    break
                }

                var turnToolResults: [LCAgentContentBlock] = []
                turnToolResults.reserveCapacity(toolCalls.count)
                pendingPartialToolResults = []

                // Corrective loop guard: detect the same canonical tool-call batch
                // repeated 5 times in a row and steer the model to change approach.
                let batchSignature = toolCalls.map { "\($0.name)(\($0.inputJSON))" }.joined(separator: "|")
                if batchSignature == lastToolBatchSignature {
                    repeatedToolBatchCount += 1
                } else {
                    lastToolBatchSignature = batchSignature
                    repeatedToolBatchCount = 1
                }
                if repeatedToolBatchCount >= 5 && loopGuardInjections < 2 {
                    loopGuardInjections += 1
                    repeatedToolBatchCount = 0
                    currentThread.messages.append(
                        LCAgentMessage(
                            role: .user,
                            blocks: [.text("[Loop guard] You repeated the same tool call pattern 5 times. Change the operation or choose a different tool; summarize findings and yield if the task is complete.")]
                        )
                    )
                    currentThread.updatedAt = Date()
                    persistCurrentThread(saveEvenIfEmpty: true)
                    detailText = "Repeated tool call detected — steering model…"
                    refreshStatusSummary()
                }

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
            let hitTurnLimit = hasTurnLimit && !finishedByModel && currentTurnIndex >= maxTurns
            currentTurnIndex = 0
            activeRunTask = nil
            currentThread.wasInterrupted = hitTurnLimit
            if hitTurnLimit {
                let notice = "Step limit reached (\(maxTurns)/\(maxTurns)). Resume to continue the task, or raise Max Turns in Agent Settings (0 = unlimited)."
                currentThread.lastError = notice
                lastErrorKind = .other
                detailText = notice
                phaseText = "Step Limit"
            }
            currentThread.updatedAt = Date()
            resetLiveStreamingBuffers()
            liveText = ""
            liveThinking = ""
            liveWritePreview = nil
            if !hitTurnLimit {
                phaseText = "Ready"
                detailText = ""
            }
            persistCurrentThread(saveEvenIfEmpty: false, immediate: true)
            refreshStatusSummary()
            finishContinuedProcessingTask(success: !hitTurnLimit)

            postLocalNotificationIfBackgrounded(
                title: hitTurnLimit ? "LiveContainer Agent Step Limit" : "LiveContainer Agent Finished",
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
}
