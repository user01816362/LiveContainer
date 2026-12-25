//
//  LCAgentSessionManager+PromptingAndTurns.swift
//  LiveContainerSwiftUI
//
//  Prompt submission, mid-run steering, structured ask_user responses, edit/resend, and turn branching.
//

import Foundation

extension LCAgentSessionManager {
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
        LCAgentSubagentRunner.cancelChildren(of: currentThread.id)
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

    func subagentChild(sessionID raw: String) -> LCAgentSubagentKind? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return subagentChildren[key]
    }

    func noteSubagentChild(_ sessionID: UUID, kind: LCAgentSubagentKind) {
        subagentChildren[sessionID.uuidString.lowercased()] = kind
    }

    /// The visible thread is about to be replaced. Children belong to the thread
    /// that spawned them, so they are cancelled and then forgotten: a late result
    /// no longer matches `currentThread.id` and is dropped.
    func discardSubagents() {
        LCAgentSubagentRunner.cancelChildren(of: currentThread.id)
        subagentChildren.removeAll()
        deliveredSubagentResults.removeAll()
    }

    /// One report per finished child. Injected as a user message, then the parent
    /// takes a turn only when it is idle — a running parent picks it up with the
    /// messages it already re-reads at the start of its next step. A result only
    /// lands on the thread that spawned it; switching chats drops it rather than
    /// writing it into the thread now on screen.
    func deliverSubagentResult(
        _ result: LCAgentSubagentResult,
        description: String,
        parentSessionID: UUID
    ) {
        guard currentThread.id == parentSessionID else { return }
        guard deliveredSubagentResults.insert(result.sessionID).inserted else { return }
        guard result.sessionID != currentThread.id else { return }
        guard subagentChildren[result.sessionID.uuidString.lowercased()] != nil else { return }

        currentThread.messages.append(
            LCAgentMessage(
                role: .user,
                blocks: [.text(LCAgentSubagentTool.backgroundResult(
                    sessionID: result.sessionID,
                    state: result.state,
                    description: description,
                    body: result.text
                ))]
            )
        )
        currentThread.updatedAt = Date()
        persistCurrentThread(saveEvenIfEmpty: true)

        guard !isRunning else { return }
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

    func finalizePendingRegenerationIfNeeded() {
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

    func resetTransientRunTrackingState() {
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
}
