//
//  LCAgentToolRegistry.swift
//  LiveContainerSwiftUI
//
//  Tool execution outcome, core registry enum, combined tool definitions assembly, main execute router, and shared helpers.
//

import Foundation

// MARK: - Tool Execution Outcome

struct LCAgentToolExecutionOutcome: Sendable {
    let content: String
    let isError: Bool
    let imageBase64: String?
    let fileChange: LCAgentFileChangeSummary?
    let pendingQuestions: [LCAgentQuestion]?

    init(
        content: String,
        isError: Bool = false,
        imageBase64: String? = nil,
        fileChange: LCAgentFileChangeSummary? = nil,
        pendingQuestions: [LCAgentQuestion]? = nil
    ) {
        self.content = content
        self.isError = isError
        self.imageBase64 = imageBase64
        self.fileChange = fileChange
        self.pendingQuestions = pendingQuestions
    }
}

enum LCAgentToolRegistry {
    static let maxReadFileBytes = 2 * 1024 * 1024
    static let maxGrepFileBytes = 1024 * 1024
    private static let maxToolOutputChars = 28_000
    static let maxAppleDocsBytes = 8 * 1024

    // MARK: - Tool Definitions (All LiveContainer-Native Tools)

    static let allDefinitions: [LCAgentToolDefinition] = (
        coreToolDefinitions + [
        LCAgentToolSpilloverStore.toolDefinition,
        LCStoreAgentTool.definition,
        LCAgentToolsetRouter.toolDefinition,
        LCAgentFileManagerTools.toolDefinition,
        LCAgentSDKTools.toolDefinition,
        LCMCPClientManager.mcpManageToolDefinition,
        LCAgentImageGenTool.generateImageToolDefinition,
        LCAgentSkillManager.skillsManageToolDefinition,
        LCAgentMemoryManager.agentMemoryToolDefinition,
        LCAgentMemoryManager.agentSessionsToolDefinition,
        LCAgentSubagentTool.definition
    ] + LCStoreAgentToolDecrypt.definitions
      + LCStoreAgentToolDownload.definitions
      + LCAgentSelfConfigTools.toolDefinitions
      + LCAgentLiveContainerTools.toolDefinitions
      + LCAgentBinaryPatchTools.toolDefinitions
      + LCAgentExtendedAppTools.toolDefinitions
      + LCAgentExtendedDevTools.toolDefinitions
      + LCAgentARM64RETools.toolDefinitions
      + LCAgentForensicsTools.toolDefinitions
      + LCAgentWebTools.toolDefinitions
      + LCAgentNetworkTools.toolDefinitions
      + LCAgentLinuxTools.toolDefinitions
      + LCAgentSignerTools.toolDefinitions
    ).map(LCAgentToolMetadata.classify(tool:))

    // MARK: - Execution Dispatcher

    static func execute(
        call: LCAgentToolCall,
        activeProjectId: String?,
        buildBridge: (any LCAgentBuildBridge)? = nil,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> LCAgentToolExecutionOutcome {
        let args = call.decodedArguments() ?? [:]

        switch call.name {
        // Workspace / Project
        case "list_projects":
            return executeListProjects(activeProjectId: activeProjectId)
        case "create_project":
            return executeCreateProject(args: args)
        case "list_files":
            return executeListFiles(args: args, activeProjectId: activeProjectId)
        case "read_file":
            return executeReadFile(args: args, activeProjectId: activeProjectId)
        case "write_file":
            return executeWriteFile(args: args, activeProjectId: activeProjectId)
        case "edit_file":
            return executeEditFile(args: args, activeProjectId: activeProjectId)
        case "delete_file":
            return executeDeleteFile(args: args, activeProjectId: activeProjectId)
        case "grep_files":
            return executeGrepFiles(args: args, activeProjectId: activeProjectId)

        // LiveContainer Apps, Forensic Inspection & Multitask
        case "list_installed_apps":
            return await executeListInstalledApps(args: args)
        case "app_list_files":
            return await executeAppListFiles(args: args)
        case "app_read_file":
            return await executeAppReadFile(args: args)
        case "open_app_debug_studio":
            return await LCAgentLiveContainerTools.executeOpenAppDebugStudio(args: args, progressHandler: progressHandler)

        // Live LCDebugAgent Runtime Inspection & QA Driving
        case "debug_status":
            return await executeDebugStatus()
        case "debug_read_logs":
            return await executeDebugReadLogs(args: args)
        case "debug_read_network":
            return await executeDebugReadNetwork(args: args)
        case "debug_capture_screenshot":
            return await executeDebugCaptureScreenshot(args: args)
        case "debug_drive_ui":
            return await executeDebugDriveUI(args: args)
        case "debug_view_hierarchy":
            return await executeDebugViewHierarchy(args: args)
        case "debug_read_tests":
            return await executeDebugReadTests()

        // Host iOS Network Diagnostics (privacy-gated)
        case "network_inspect":
            return await LCAgentNetworkTools.execute(args: args)
        case "lan_devices":
            return await LCAgentLANDiscovery.discover(args: args)

        // Binary Dump Manager
        case "dump_create_from_app":
            return await executeDumpCreateFromApp(args: args, progressHandler: progressHandler)
        case "dumps_list":
            return await executeDumpsList(args: args)
        case "dump_summary":
            return await executeDumpSummary(args: args)
        case "dump_search":
            return await executeDumpSearch(args: args)
        case "dump_read_file":
            return await executeDumpReadFile(args: args)
        case "dump_diff":
            return await executeDumpDiff(args: args)
        case "dump_write_note":
            return await executeDumpWriteNote(args: args)
        case "dump_delete":
            return await executeDumpDelete(args: args)

        // Docs, Memory & Human-in-the-loop
        case "apple_docs_lookup":
            return await executeAppleDocsLookup(args: args)
        case "update_project_notes":
            return executeUpdateProjectNotes(args: args, activeProjectId: activeProjectId)
        case "ask_user":
            return executeAskUser(args: args)
        case "sdk_manage":
            return await LCAgentSDKTools.execute(
                args: args,
                progressHandler: progressHandler
            )
        case "web_search", "web_fetch", "github_search", "download_file":
            if let webOutcome = await LCAgentWebTools.execute(
                toolCall: call,
                progressHandler: progressHandler
            ) {
                return webOutcome
            }
            return LCAgentToolExecutionOutcome(
                content: "Unknown web tool '\(call.name)'.",
                isError: true
            )
        case "linux_os_manage", "linux_exec", "linux_fs", "linux_browser", "github_manage":
            if let linuxOutcome = await LCAgentLinuxTools.execute(
                toolCall: call,
                progressHandler: progressHandler
            ) {
                return linuxOutcome
            }
            return LCAgentToolExecutionOutcome(
                content: "Unknown Linux/GitHub tool '\(call.name)'.",
                isError: true
            )
        case "store_discover":
            return await LCStoreAgentTool.execute(args)
        case "store_decrypt":
            return await LCStoreAgentToolDecrypt.execute(name: call.name, args: args)
        case "store_account_status", "store_download":
            return await LCStoreAgentToolDownload.execute(
                name: call.name,
                args: args,
                progressHandler: progressHandler
            )
        case "account_manage", "signer_manage":
            if let signerOutcome = await LCAgentSignerTools.execute(
                toolCall: call,
                progressHandler: progressHandler
            ) {
                return signerOutcome
            }
            return LCAgentToolExecutionOutcome(
                content: "Unknown SelfSigner tool '\(call.name)'.",
                isError: true
            )

        // Core Engine Meta-Tools, Self-Config, Image Gen, Skills, Memory & File Manager
        case "read_tool_output":
            return await LCAgentToolSpilloverStore.execute(toolCall: call)
        case "load_toolset":
            return LCAgentToolExecutionOutcome(
                content: "load_toolset must be handled by the active agent session manager.",
                isError: true
            )
        case "agent_settings":
            if let settingsOutcome = await LCAgentSelfConfigTools.execute(toolCall: call) {
                return settingsOutcome
            }
            return LCAgentToolExecutionOutcome(
                content: "Unknown agent settings tool '\(call.name)'.",
                isError: true
            )
        case "generate_image":
            if let imageOutcome = await LCAgentImageGenTool.execute(toolCall: call) {
                return imageOutcome
            }
            return LCAgentToolExecutionOutcome(
                content: "Unknown image generation tool '\(call.name)'.",
                isError: true
            )
        case "skills_manage":
            let projectRoot = activeProjectId.map { LCStudioProjectStore.projectDirectory(id: $0) }
            return await LCAgentSkillManager.shared.executeSkillsManage(
                args: args,
                projectRoot: projectRoot
            )
        case "agent_memory":
            let isIncognito = await MainActor.run { LCAgentSessionManager.shared.isIncognito }
            return await LCAgentMemoryManager.shared.executeAgentMemory(
                args: args,
                activeProjectId: activeProjectId,
                isIncognito: isIncognito
            )
        case "subagent":
            return await MainActor.run {
                LCAgentSubagentTool.execute(args: args, parent: LCAgentSessionManager.shared)
            }
        case "agent_sessions":
            let activeSessionId = await MainActor.run { LCAgentSessionManager.shared.currentThread.id }
            let sessionsDir = LCPath.agentDataPath.appendingPathComponent("sessions", isDirectory: true)
            return await LCAgentMemoryManager.shared.executeAgentSessions(
                args: args,
                sessionsDirectory: sessionsDir,
                activeSessionId: activeSessionId
            )
        case "lc_file_manager":
            return await LCAgentFileManagerTools.execute(args: args, activeProjectId: activeProjectId)

        default:
            if let liveContainerOutcome = await LCAgentLiveContainerTools.execute(
                toolCall: call,
                progressHandler: progressHandler
            ) {
                return liveContainerOutcome
            }
            if let binaryPatchOutcome = await LCAgentBinaryPatchTools.execute(
                toolCall: call,
                progressHandler: progressHandler
            ) {
                return binaryPatchOutcome
            }
            if let extendedAppOutcome = await LCAgentExtendedAppTools.execute(
                toolCall: call,
                progressHandler: progressHandler
            ) {
                return extendedAppOutcome
            }
            if let extendedDevOutcome = await LCAgentExtendedDevTools.execute(
                toolCall: call,
                activeProjectId: activeProjectId,
                progressHandler: progressHandler
            ) {
                return extendedDevOutcome
            }
            if let arm64Outcome = await LCAgentARM64RETools.execute(
                toolCall: call,
                progressHandler: progressHandler
            ) {
                return arm64Outcome
            }
            if let forensicsOutcome = await LCAgentForensicsTools.execute(
                toolCall: call,
                progressHandler: progressHandler
            ) {
                return forensicsOutcome
            }
            return LCAgentToolExecutionOutcome(
                content: "Unknown tool '\(call.name)'.",
                isError: true
            )
        }
    }

    // MARK: - General Helpers

    static func schema(
        properties: [String: LCJSONValue],
        required: [String]
    ) -> [String: LCJSONValue] {
        var dict: [String: LCJSONValue] = [
            "type": .string("object"),
            "properties": .object(properties)
        ]
        if !required.isEmpty {
            dict["required"] = .array(required.map { .string($0) })
        }
        return dict
    }

    static func prop(_ type: String, _ description: String) -> LCJSONValue {
        .object([
            "type": .string(type),
            "description": .string(description)
        ])
    }

    static func findExactRanges(of needle: String, in haystack: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var searchStart = haystack.startIndex
        while searchStart < haystack.endIndex,
              let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            ranges.append(range)
            searchStart = range.upperBound
        }
        return ranges
    }

    static func truncateOutput(_ text: String, limit: Int = maxToolOutputChars) -> String {
        guard text.count > limit else { return text }
        let kept = String(text.prefix(limit))
        return "\(kept)\n… [truncated \(text.count - limit) chars]"
    }

    static func truncateUTF8Bytes(_ text: String, maxBytes: Int, label: String? = nil) -> String {
        let utf8 = text.utf8
        guard utf8.count > maxBytes else { return text }
        let resolvedLabel = label ?? "\(max(1, maxBytes / 1024)) KB"
        let suffix = "\n… [truncated to \(resolvedLabel)]"
        let targetBudget = max(0, maxBytes - suffix.utf8.count)
        var currentIndex = text.startIndex
        var byteCount = 0
        while currentIndex < text.endIndex {
            let nextIndex = text.index(after: currentIndex)
            let charBytes = text[currentIndex..<nextIndex].utf8.count
            if byteCount + charBytes > targetBudget {
                break
            }
            byteCount += charBytes
            currentIndex = nextIndex
        }
        return String(text[..<currentIndex]) + suffix
    }
}
