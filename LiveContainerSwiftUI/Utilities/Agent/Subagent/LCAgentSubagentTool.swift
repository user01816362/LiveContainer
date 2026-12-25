//
//  LCAgentSubagentTool.swift
//  LiveContainerSwiftUI
//
//  The one spawn tool. It returns immediately with a session id and the child
//  reports back once, as a <background-result> message on the parent thread.
//  Passing session_id continues that same child; it cannot address another
//  session's child.
//

import Foundation

enum LCAgentSubagentTool {
    static let toolName = "subagent"

    static let definition = LCAgentToolDefinition(
        name: toolName,
        description: """
        Spawn a child agent for one well-defined task. It runs in the background and returns immediately with a sessionID. \
        You receive a single <background-result kind="subagent"> message when it finishes. Do not poll, sleep, or redo its work. \
        Pass session_id to continue that same child. New children start empty, so the prompt must carry everything they need. \
        Use 'explore' for read-only investigation and 'general' when the task may change files.
        """,
        inputSchema: LCAgentToolRegistry.schema(
            properties: [
                "agent": LCAgentToolRegistry.prop("string", "Child kind: 'explore' (read-only) or 'general' (can modify). Default 'explore'."),
                "description": LCAgentToolRegistry.prop("string", "3-5 word label shown for this task."),
                "prompt": LCAgentToolRegistry.prop("string", "Complete task. The child sees none of this conversation, so include the context it needs."),
                "session_id": LCAgentToolRegistry.prop("string", "Optional. Continue the child session returned by an earlier subagent call.")
            ],
            required: ["description", "prompt"]
        ),
        executionMode: .serialMutating,
        group: .core,
        deferLoading: false
    )

    @MainActor
    static func execute(
        args: [String: LCJSONValue],
        parent: LCAgentSessionManager
    ) -> LCAgentToolExecutionOutcome {
        let description = (args["description"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = (args["prompt"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !description.isEmpty, !prompt.isEmpty else {
            return LCAgentToolExecutionOutcome(
                content: "subagent requires both 'description' and 'prompt'.",
                isError: true
            )
        }

        let rawKind = (args["agent"]?.stringValue ?? "explore")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let kind = LCAgentSubagentKind(rawValue: rawKind) else {
            return LCAgentToolExecutionOutcome(
                content: "Unknown subagent '\(rawKind)'. Use 'explore' or 'general'.",
                isError: true
            )
        }

        let parentSessionID = parent.currentThread.id
        if let rawSession = args["session_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawSession.isEmpty {
            guard let existing = parent.subagentChild(sessionID: rawSession) else {
                return LCAgentToolExecutionOutcome(
                    content: "Session \(rawSession) is not a subagent of this session. Omit session_id to start a new one.",
                    isError: true
                )
            }
            if LCAgentSubagentRunner.runningCount() >= LCAgentSubagentRunner.maxConcurrent {
                return LCAgentToolExecutionOutcome(
                    content: "Subagent limit reached (\(LCAgentSubagentRunner.maxConcurrent) running). Wait for a <background-result> before continuing one.",
                    isError: true
                )
            }
            guard let resumeID = UUID(uuidString: rawSession) else {
                return LCAgentToolExecutionOutcome(
                    content: "Session \(rawSession) is not a valid session id.",
                    isError: true
                )
            }
            if LCAgentSubagentRunner.isRunning(resumeID) {
                return LCAgentToolExecutionOutcome(
                    content: "Session \(rawSession) is still running. Wait for its <background-result> before sending a follow-up.",
                    isError: true
                )
            }
            return launch(
                kind: existing,
                description: description,
                prompt: prompt,
                parent: parent,
                parentSessionID: parentSessionID,
                resume: resumeID
            )
        }

        if parent.subagentDepth >= LCAgentSubagentRunner.maxDepth {
            return LCAgentToolExecutionOutcome(
                content: "Subagent depth limit reached (\(LCAgentSubagentRunner.maxDepth)). Finish the task yourself.",
                isError: true
            )
        }
        if LCAgentSubagentRunner.runningCount() >= LCAgentSubagentRunner.maxConcurrent {
            return LCAgentToolExecutionOutcome(
                content: "Subagent limit reached (\(LCAgentSubagentRunner.maxConcurrent) running). Wait for one to finish, then start this one.",
                isError: true
            )
        }

        return launch(
            kind: kind,
            description: description,
            prompt: prompt,
            parent: parent,
            parentSessionID: parentSessionID
        )
    }

    @MainActor
    private static func launch(
        kind: LCAgentSubagentKind,
        description: String,
        prompt: String,
        parent: LCAgentSessionManager,
        parentSessionID: UUID,
        resume: UUID? = nil
    ) -> LCAgentToolExecutionOutcome {
        let request = LCAgentSubagentRequest(
            kind: kind,
            description: description,
            prompt: prompt,
            parentSessionID: parentSessionID,
            parentDepth: parent.subagentDepth,
            projectId: parent.activeRunProjectId ?? parent.activeProjectId,
            loadedGroups: parent.currentThread.loadedToolGroups,
            config: parent.activeRunEffectiveConfig ?? parent.config,
            isIncognito: parent.isIncognito
        )
        guard let started = LCAgentSubagentRunner.start(request, resume: resume, onComplete: { result in
            Task { @MainActor in
                LCAgentSessionManager.shared.deliverSubagentResult(
                    result,
                    description: description,
                    parentSessionID: parentSessionID
                )
            }
        }) else {
            return LCAgentToolExecutionOutcome(
                content: "Could not start the subagent. The depth or concurrency limit was reached.",
                isError: true
            )
        }
        parent.noteSubagentChild(started.sessionID, kind: kind)
        let id = started.sessionID.uuidString.lowercased()
        return LCAgentToolExecutionOutcome(
            content: """
            The subagent is working in the background (sessionID: \(id)). You will receive a <background-result kind="subagent"> message when it finishes.
            Do not poll, sleep, or redo its work. Keep working on something else, or tell the user what you started and stop.
            To continue this same child later, call subagent again with session_id "\(id)".
            """
        )
    }

    static func backgroundResult(sessionID: UUID, state: String, description: String, body: String) -> String {
        let safeDescription = description
            .replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: "\n", with: " ")
        return """
        <background-result kind="subagent" sessionID="\(sessionID.uuidString.lowercased())" state="\(state)" description="\(safeDescription)">
        \(body)
        </background-result>
        """
    }
}
