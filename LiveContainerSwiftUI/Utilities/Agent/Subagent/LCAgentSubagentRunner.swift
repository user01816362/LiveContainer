//
//  LCAgentSubagentRunner.swift
//  LiveContainerSwiftUI
//
//  Bounded child agent. Owns its own messages and calls the model and the tool
//  registry directly, so it never writes the visible chat thread. Depth 1: the
//  `subagent` tool is not in a child's tool list. Concurrency is capped at 3 and
//  the slot is released when the one result is delivered, not by a close call.
//

import Foundation

enum LCAgentSubagentKind: String, Sendable {
    case explore
    case general

    var allowsMutatingTools: Bool { self == .general }
}

struct LCAgentSubagentRequest: Sendable {
    let kind: LCAgentSubagentKind
    let description: String
    let prompt: String
    let parentSessionID: UUID
    let parentDepth: Int
    let projectId: String?
    let loadedGroups: Set<LCAgentToolGroup>
    let config: LCAgentProviderConfig
    let isIncognito: Bool
}

struct LCAgentSubagentResult: Sendable {
    let sessionID: UUID
    let state: String
    let text: String
}

enum LCAgentSubagentRunner {
    static let maxDepth = 1
    static let maxConcurrent = 3
    static let childStepLimit = 12

    private static let gate = LCAgentSubagentGate()

    static func runningCount() -> Int {
        gate.runningCount()
    }

    /// Starts a child and returns as soon as the slot is taken. The result is
    /// delivered exactly once, through `onComplete`, including on cancel.
    static func start(
        _ request: LCAgentSubagentRequest,
        onComplete: @escaping @Sendable (LCAgentSubagentResult) -> Void
    ) -> LCAgentSubagentResult? {
        guard request.parentDepth < maxDepth else { return nil }
        guard gate.tryAcquire() else { return nil }

        let sessionID = UUID()
        let task = Task.detached(priority: .userInitiated) {
            let result = await run(request, sessionID: sessionID)
            gate.release()
            onComplete(result)
        }
        gate.track(sessionID, parent: request.parentSessionID, task: task)
        return LCAgentSubagentResult(sessionID: sessionID, state: "running", text: "")
    }

    static func cancelChildren(of parentSessionID: UUID) {
        gate.cancelChildren(of: parentSessionID)
    }

    // MARK: - Child loop

    private static func run(_ request: LCAgentSubagentRequest, sessionID: UUID) async -> LCAgentSubagentResult {
        var messages: [LCAgentMessage] = [
            LCAgentMessage(
                role: .user,
                blocks: [.text("You are a subagent spawned by another session.\n\n\(request.prompt)")]
            )
        ]
        let tools = toolsForChild(request)
        let systemPrompt = systemPrompt(for: request)
        var lastText = ""
        var repeatedSignature = ""
        var repeatedCount = 0

        for step in 1...childStepLimit {
            if Task.isCancelled {
                return LCAgentSubagentResult(sessionID: sessionID, state: "cancelled", text: partialOr(lastText, "Subagent cancelled."))
            }

            let remaining = childStepLimit - step
            if remaining == 2 || remaining == 1 {
                messages.append(
                    LCAgentMessage(
                        role: .user,
                        blocks: [.text("[Budget notice] \(remaining + 1) step(s) remain. Wrap up now: report what you found and what is left. Do not start new work.")]
                    )
                )
            }
            let isLastStep = step == childStepLimit
            if isLastStep {
                messages.append(
                    LCAgentMessage(
                        role: .user,
                        blocks: [.text("[System] This is your last step: tools are disabled. Reply with your findings.")]
                    )
                )
            }

            let overhead = LCAgentSessionManager.estimateTextTokens(systemPrompt)
                + LCAgentSessionManager.estimateToolDefinitionsTokens(isLastStep ? [] : tools)
            let apiMessages = LCAgentSessionManager.compactMessagesForAPI(
                messages,
                contextWindow: 100_000,
                reservedOverheadTokens: overhead
            )

            let turn: ChildTurn
            do {
                turn = try await streamOneTurn(
                    config: request.config,
                    systemPrompt: systemPrompt,
                    messages: apiMessages,
                    tools: isLastStep ? [] : tools
                )
            } catch is CancellationError {
                return LCAgentSubagentResult(sessionID: sessionID, state: "cancelled", text: partialOr(lastText, "Subagent cancelled."))
            } catch {
                let note = partialOr(lastText, error.localizedDescription)
                return LCAgentSubagentResult(sessionID: sessionID, state: "error", text: note)
            }

            if let text = finalText(in: turn.blocks) {
                lastText = text
            }
            messages.append(LCAgentMessage(role: .assistant, blocks: turn.blocks, usage: turn.usage))

            let calls = turn.blocks.compactMap { block -> LCAgentToolCall? in
                if case .toolUse(let call) = block { return call }
                return nil
            }
            if calls.isEmpty {
                return LCAgentSubagentResult(
                    sessionID: sessionID,
                    state: "completed",
                    text: partialOr(lastText, "Subagent finished without a written answer.")
                )
            }

            let signature = calls.map { "\($0.name)(\($0.inputJSON))" }.joined(separator: "|")
            repeatedCount = signature == repeatedSignature ? repeatedCount + 1 : 1
            repeatedSignature = signature
            if repeatedCount >= 5 {
                messages.append(
                    LCAgentMessage(
                        role: .user,
                        blocks: [.text("[Loop guard] You repeated the same tool call 5 times. Report what you have and stop.")]
                    )
                )
                repeatedCount = 0
            }

            let results = await execute(calls, request: request)
            messages.append(LCAgentMessage(role: .tool, blocks: results))
        }

        return LCAgentSubagentResult(
            sessionID: sessionID,
            state: "completed",
            text: partialOr(lastText, "Step limit reached before the subagent wrote an answer.")
        )
    }

    private struct ChildTurn {
        let blocks: [LCAgentContentBlock]
        let usage: LCAgentTokenUsage
    }

    private static func streamOneTurn(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition]
    ) async throws -> ChildTurn {
        var blocks: [LCAgentContentBlock]?
        var usage = LCAgentTokenUsage()
        var text = ""
        let stream = LCAgentLLMClient.streamTurn(
            config: config,
            systemPrompt: systemPrompt,
            messages: messages,
            tools: tools
        )
        for try await event in stream {
            try Task.checkCancellation()
            switch event {
            case .textDelta(let delta):
                text += delta
            case .completedTurn(let completed, let completedUsage, _):
                blocks = completed
                usage = completedUsage
            case .thinkingDelta, .toolInputDelta, .retryStatus:
                break
            }
        }
        if let blocks, !blocks.isEmpty {
            return ChildTurn(blocks: blocks, usage: usage)
        }
        return ChildTurn(blocks: text.isEmpty ? [] : [.text(text)], usage: usage)
    }

    private static func execute(
        _ calls: [LCAgentToolCall],
        request: LCAgentSubagentRequest
    ) async -> [LCAgentContentBlock] {
        var results: [LCAgentContentBlock] = []
        results.reserveCapacity(calls.count)
        let runs = LCAgentParallelExecutor.partition(calls)
        for run in runs {
            if Task.isCancelled { break }
            switch run {
            case .parallelReadOnly(let entries):
                let merged = await LCAgentParallelExecutor.executeParallelRun(entries) { call in
                    await executeOne(call, request: request)
                }
                for (_, call, outcome) in merged {
                    results.append(resultBlock(call, outcome))
                }
            case .serial(_, let call):
                let outcome = await executeOne(call, request: request)
                results.append(resultBlock(call, outcome))
            }
        }
        return results
    }

    private static func executeOne(
        _ call: LCAgentToolCall,
        request: LCAgentSubagentRequest
    ) async -> LCAgentToolExecutionOutcome {
        if call.name == "subagent" {
            return LCAgentToolExecutionOutcome(
                content: "Subagent depth limit reached (\(maxDepth)). A subagent cannot start another subagent. Finish the task yourself.",
                isError: true
            )
        }
        if call.name == "ask_user" {
            return LCAgentToolExecutionOutcome(
                content: "A background subagent cannot ask the user. Decide from the task you were given, or report the choice in your final answer.",
                isError: true
            )
        }
        // These read or write the visible session and its settings. A child has
        // no session of its own, so letting it call them acts on the chat the
        // user is looking at now, which may no longer be the one that spawned it.
        if Self.sessionBoundTools.contains(call.name) {
            return LCAgentToolExecutionOutcome(
                content: "A background subagent cannot use '\(call.name)' because it belongs to the visible chat session. Report what the parent should do instead.",
                isError: true
            )
        }
        if !request.kind.allowsMutatingTools && LCAgentToolMetadata.executionMode(for: call) == .serialMutating {
            return LCAgentToolExecutionOutcome(
                content: "The explore subagent is read-only. '\(call.name)' changes state. Report what you found instead.",
                isError: true
            )
        }
        return await LCAgentToolRegistry.execute(
            call: call,
            activeProjectId: request.projectId,
            buildBridge: nil,
            progressHandler: nil
        )
    }

    private static func resultBlock(_ call: LCAgentToolCall, _ outcome: LCAgentToolExecutionOutcome) -> LCAgentContentBlock {
        .toolResult(
            LCAgentToolResultPayload(
                toolUseId: call.id,
                name: call.name,
                content: LCAgentToolRegistry.truncateOutput(outcome.content),
                isError: outcome.isError
            )
        )
    }

    // MARK: - Tool selection

    /// Tools whose implementation reads `LCAgentSessionManager.shared` — the
    /// visible chat, its incognito flag, or its provider settings. A child must
    /// not see them: it would act on whatever session is on screen.
    private static let sessionBoundTools: Set<String> = [
        "agent_memory", "agent_sessions", "agent_settings", "studio_manage",
        "load_toolset", "skills_manage", "mcp_manage"
    ]

    private static let exploreTools: Set<String> = [
        "read_file", "list_files", "grep_files", "list_projects",
        "web_search", "web_fetch", "apple_docs_lookup",
        "list_installed_apps", "app_get_details", "app_list_files", "app_read_file",
        "dumps_list", "dump_summary", "dump_search", "dump_read_file",
        "read_tool_output"
    ]

    private static func toolsForChild(_ request: LCAgentSubagentRequest) -> [LCAgentToolDefinition] {
        let all = LCAgentToolRegistry.allDefinitions.filter { $0.name != "subagent" }
        switch request.kind {
        case .explore:
            return all
                .filter { exploreTools.contains($0.name) }
                .sorted { $0.name < $1.name }
        case .general:
            let allowed = Set(request.loadedGroups).union([.core])
            return all
                .filter { allowed.contains($0.group) && $0.name != "ask_user" && !sessionBoundTools.contains($0.name) }
                .sorted { $0.name < $1.name }
        }
    }

    private static func systemPrompt(for request: LCAgentSubagentRequest) -> String {
        let posture = request.kind == .explore
            ? "You are read-only. Do not modify files, settings, or apps. Report findings."
            : "You may use the tools you were given. Do not ask the user questions; decide or report the choice."
        return """
        You are a subagent spawned by the LiveContainer Studio Agent to handle one task, then stop.
        \(posture)
        Do not start another subagent. Return a concise final answer with the files, facts, and anything left unfinished.
        """
    }

    private static func finalText(in blocks: [LCAgentContentBlock]) -> String? {
        let text = blocks.compactMap { block -> String? in
            if case .text(let value) = block { return value }
            return nil
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func partialOr(_ text: String, _ fallback: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }
}

/// Process-wide cap. Slots are released by the runner when a child finishes,
/// so a completed child cannot leak one the way an unclosed agent does.
private final class LCAgentSubagentGate: @unchecked Sendable {
    private let lock = NSLock()
    private var running = 0
    private var tasks: [UUID: (parent: UUID, task: Task<Void, Never>)] = [:]

    func runningCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard running < LCAgentSubagentRunner.maxConcurrent else { return false }
        running += 1
        return true
    }

    func release() {
        lock.lock()
        defer { lock.unlock() }
        running = max(0, running - 1)
    }

    func track(_ sessionID: UUID, parent: UUID, task: Task<Void, Never>) {
        lock.lock()
        tasks[sessionID] = (parent, task)
        lock.unlock()
    }

    func cancelChildren(of parent: UUID) {
        lock.lock()
        let matched = tasks.filter { $0.value.parent == parent }.map(\.key)
        let taken = matched.compactMap { tasks.removeValue(forKey: $0)?.task }
        lock.unlock()
        taken.forEach { $0.cancel() }
    }
}
