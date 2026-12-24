//
//  LCAgentToolsetRouter.swift
//  LiveContainerSwiftUI
//
//  Tiered tool loading router supporting:
//  - Native Anthropic BM25 tool search (`defer_loading: true` + `tool_search_tool_bm25_20251119`)
//  - Universal sticky `load_toolset` meta-tool for OpenAI, Gemini, Bedrock, Custom/Local
//  - Automatic zero-turn pre-activation of `.binaryRE` (attached dump),
//    `.debugRuntime` (Debug Studio active), and `.studioIDE` (active project or Builder)
//

import Foundation

enum LCAgentToolsetRouter {
    static let anthropicToolSearchBetaHeader = "advanced-tool-use-2025-11-20"
    static let anthropicToolSearchType = "tool_search_tool_bm25_20251119"
    static let anthropicToolSearchName = "tool_search_tool_bm25"

    static let domainGroups: [LCAgentToolGroup] = [
        .binaryRE,
        .debugRuntime,
        .appOpsContainers,
        .studioIDE,
        .linuxCLI,
        .selfSigner
    ]

    // MARK: - `load_toolset` Tool Definition

    static let toolDefinition = LCAgentToolDefinition(
        name: "load_toolset",
        description: "Unlock one or more specialized domain tool groups for this session so their tools become available on the next turn. Groups stay loaded once unlocked.",
        inputSchema: [
            "type": .string("object"),
            "properties": .object([
                "groups": .object([
                    "type": .string("array"),
                    "description": .string("Domain tool groups to unlock: 'binary_re', 'debug_runtime', 'app_ops_containers', 'studio_ide', 'linux_cli', 'self_signer'."),
                    "items": .object([
                        "type": .string("string"),
                        "enum": .array([
                            .string(LCAgentToolGroup.binaryRE.rawValue),
                            .string(LCAgentToolGroup.debugRuntime.rawValue),
                            .string(LCAgentToolGroup.appOpsContainers.rawValue),
                            .string(LCAgentToolGroup.studioIDE.rawValue),
                            .string(LCAgentToolGroup.linuxCLI.rawValue),
                            .string(LCAgentToolGroup.selfSigner.rawValue)
                        ])
                    ])
                ])
            ]),
            "required": .array([.string("groups")])
        ],
        executionMode: .serialMutating,
        group: .core,
        deferLoading: false
    )

    // MARK: - Provider Capability & Selection

    static func supportsAnthropicToolSearch(config: LCAgentProviderConfig) -> Bool {
        // Use the universal cache-safe sticky `load_toolset` tiered router across all providers
        // (including Anthropic Claude Haiku 4.5, Sonnet 4.6, Opus 4.6, Bedrock, OpenAI, Gemini, and proxies)
        // to avoid native Anthropic tool-search incompatibilities (`cache_control` on `defer_loading`,
        // `server_tool_use`/`tool_search_tool_result` SSE blocks, `pause_turn` empty responses,
        // and Claude 3.x / Haiku 4.5 HTTP 400s).
        _ = config
        return false
    }

    static func autoPreActivatedGroups(
        hasActiveDump: Bool,
        isDebugStudioActive: Bool,
        hasActiveProjectOrBuilder: Bool = false,
        isLinuxWorkspacePresented: Bool = false,
        isSelfSignerHubPresented: Bool = false
    ) -> Set<LCAgentToolGroup> {
        var groups: Set<LCAgentToolGroup> = []
        if hasActiveDump {
            groups.insert(.binaryRE)
        }
        if isDebugStudioActive {
            groups.insert(.debugRuntime)
        }
        if hasActiveProjectOrBuilder {
            groups.insert(.studioIDE)
        }
        if isLinuxWorkspacePresented {
            groups.insert(.linuxCLI)
        }
        if isSelfSignerHubPresented {
            groups.insert(.selfSigner)
        }
        return groups
    }

    /// Selects the exact ordered list of tools to transmit for the current LLM turn.
    static func selectToolsForTurn(
        allTools: [LCAgentToolDefinition],
        config: LCAgentProviderConfig,
        loadedGroups: Set<LCAgentToolGroup>,
        isAppleOnDevice: Bool
    ) -> [LCAgentToolDefinition] {
        guard !isAppleOnDevice else { return [] }

        // Plan mode enforces read-only at the registry level: mutating tools are
        // never transmitted, so even shell execution cannot alter the workspace.
        let effectiveTools = config.agentMode.allowsMutatingTools
            ? allTools
            : allTools.filter { $0.executionMode != .serialMutating }

        if supportsAnthropicToolSearch(config: config) {
            // Anthropic native BM25 tool search: send core tools + pre-activated groups eagerly,
            // and all remaining domain tools with `deferLoading = true` (omitting `load_toolset`).
            let filtered = effectiveTools.filter { $0.name != toolDefinition.name }
            return filtered.map { tool in
                let shouldDefer = tool.deferLoading && !loadedGroups.contains(tool.group)
                guard shouldDefer != tool.deferLoading else { return tool }
                return LCAgentToolDefinition(
                    name: tool.name,
                    description: tool.description,
                    inputSchema: tool.inputSchema,
                    executionMode: tool.executionMode,
                    group: tool.group,
                    deferLoading: shouldDefer
                )
            }
        }

        // OpenAI / Gemini / Bedrock / Custom / Local:
        // Send core tools (including `load_toolset`) + sticky loaded domain groups in deterministic sorted order.
        let orderedGroups: [LCAgentToolGroup] = [.core] + domainGroups.filter { loadedGroups.contains($0) }
        var selected: [LCAgentToolDefinition] = []
        selected.reserveCapacity(effectiveTools.count)

        for group in orderedGroups {
            let groupTools = effectiveTools
                .filter { $0.group == group }
                .sorted { $0.name < $1.name }
            for tool in groupTools {
                if tool.deferLoading {
                    selected.append(
                        LCAgentToolDefinition(
                            name: tool.name,
                            description: tool.description,
                            inputSchema: tool.inputSchema,
                            executionMode: tool.executionMode,
                            group: tool.group,
                            deferLoading: false
                        )
                    )
                } else {
                    selected.append(tool)
                }
            }
        }

        return selected
    }

    /// Concise static catalog appended to the system prompt on non-Anthropic providers
    /// so the model knows when to call `load_toolset`.
    static let nonAnthropicCatalogPrompt: String = """
    Deferred domain toolsets (call `load_toolset(groups: [...])` once to unlock for this session):
    - `binary_re`: ARM64 disassembly/xrefs/assembler, Mach-O inspect & patch, security triage, crash analysis, bundle resources, IPA repack/sign, dump diff/notes/manage.
    - `debug_runtime`: Debug Studio open, live telemetry/status, console logs, network capture, screenshots, automated UI driving, view hierarchy, runtime inspection.
    - `app_ops_containers`: App settings (JIT launch scripts, Settings.bundle prefs, auto-clean stats), lifecycle/launch/multitask/install/uninstall/resign, data containers & privacy profiles (`apply_current_device`, presets), cache `estimate`/`deep_clean`, SQLite queries, modules, AltStore sources, downloads, LiveContainer settings (certs, `developer_mode`, `LCKeepMinimizedAppsActive`, SideStore/dyld/bundle export), diagnostics.
    - `studio_ide`: Builder projects (create/write/edit/delete/notes), Swift/ObjC/C/Python/Web build & export, live lint toggles, on-device toolchain download/pause/resume/cancel/verify, online iOS SDK search/download/verify, Apple docs lookup, and `web_fetch` / `github_search` / `download_file`.
    - `linux_cli`: Linux OS create/update/install/start/stop/import/export, terminal prefs/themes/shortcuts, headless shell exec (`git`, `gh`, `python3`, `node`), guest OS filesystem read/write/mkdir/rename/delete, WKWebView browser (nav/UA/bookmarks/history/console/network/JS/snapshots), and authenticated GitHub auth (PAT/sign-out/OAuth client ID) & API/PR/workflow management.
    - `self_signer`: Apple Account/team/certificate/App ID inspection & sync (`account_manage`), loopback & pairing diagnostics, native Sign-In sheet launch, sideloaded app tracking & 2-phase VPN-split refreshing (`signer_manage`), IPA sideloading, Cryptex1 Developer Disk Image mounting, and GPS Location Simulation.
    """

    // MARK: - Execution (`load_toolset`)

    static func executeLoadToolset(
        call: LCAgentToolCall,
        allTools: [LCAgentToolDefinition],
        loadedGroups: inout Set<LCAgentToolGroup>
    ) -> LCAgentToolExecutionOutcome {
        let args = call.decodedArguments() ?? [:]
        var rawNames: [String] = []

        if let arr = args["groups"]?.arrayValue {
            for item in arr {
                if let str = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty {
                    rawNames.append(str)
                }
            }
        } else if let single = args["group"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !single.isEmpty {
            rawNames.append(single)
        }

        guard !rawNames.isEmpty else {
            let validList = domainGroups.map(\.rawValue).joined(separator: ", ")
            return LCAgentToolExecutionOutcome(
                content: "Missing required parameter 'groups'. Pass one or more of: \(validList).",
                isError: true
            )
        }

        var newlyUnlocked: [LCAgentToolGroup] = []
        var alreadyLoaded: [LCAgentToolGroup] = []
        var invalidNames: [String] = []

        for raw in rawNames {
            let normalized = raw.lowercased()
            if normalized == LCAgentToolGroup.core.rawValue {
                alreadyLoaded.append(.core)
                continue
            }
            guard let group = LCAgentToolGroup(rawValue: normalized) else {
                invalidNames.append(raw)
                continue
            }
            if loadedGroups.insert(group).inserted {
                newlyUnlocked.append(group)
            } else if !alreadyLoaded.contains(group) {
                alreadyLoaded.append(group)
            }
        }

        if newlyUnlocked.isEmpty && alreadyLoaded.isEmpty {
            let validList = domainGroups.map(\.rawValue).joined(separator: ", ")
            return LCAgentToolExecutionOutcome(
                content: "Unknown toolset group(s): \(invalidNames.joined(separator: ", ")). Valid groups: \(validList).",
                isError: true
            )
        }

        var lines: [String] = []
        if !newlyUnlocked.isEmpty {
            lines.append("Unlocked toolset group(s): \(newlyUnlocked.map(\.rawValue).joined(separator: ", ")).")
            for group in newlyUnlocked {
                let names = allTools.filter { $0.group == group }.map(\.name).sorted()
                lines.append("- \(group.rawValue) (\(names.count) tools): \(names.joined(separator: ", "))")
            }
        }
        if !alreadyLoaded.isEmpty {
            lines.append("Already active: \(alreadyLoaded.map(\.rawValue).joined(separator: ", ")).")
        }
        if !invalidNames.isEmpty {
            lines.append("Ignored unknown group(s): \(invalidNames.joined(separator: ", ")).")
        }
        lines.append("These tools are now available starting on the next turn.")
        return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
    }
}
