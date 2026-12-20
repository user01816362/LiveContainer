//
//  LCAgentSessionManager+ReviewAndCheckpoints.swift
//  LiveContainerSwiftUI
//
//  Fresh Eyes code review, APFS workspace checkpoints, turn revert, and context compaction.
//

import Foundation

extension LCAgentSessionManager {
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

    nonisolated static func estimateTextTokens(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return max(1, (text.count + 3) / 4)
    }

    nonisolated static func estimateToolDefinitionsTokens(_ tools: [LCAgentToolDefinition]) -> Int {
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

    nonisolated static func estimateTokenCount(_ messages: [LCAgentMessage]) -> Int {
        LCAgentContextCompactor.estimateTokenCount(messages)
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

    func cancelActiveReview() {
        activeReviewTask?.cancel()
        activeReviewTask = nil
        reviewThreadID = nil
        if isReviewing {
            isReviewing = false
        }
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
}
