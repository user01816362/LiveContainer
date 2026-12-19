//
//  LCMCPClientManager.swift
//  LiveContainerSwiftUI
//
//  Official Model Context Protocol (MCP) client manager supporting both
//  Streamable HTTP (2025-06-18 / 2025-03-26)
//  transport, JSON-RPC 2.0 lifecycle (initialize -> notifications/initialized
//  -> tools/list & resources/list -> tools/call & resources/read), strict tool
//  name & JSON Schema normalization for all LLM providers, Keychain auth, and
//  secret scrubbing.
//

import CryptoKit
import Foundation
import Observation

// MARK: - MCP Client Errors

enum LCMCPClientError: LocalizedError, Sendable {
    case serverNotFound(String)
    case serverDisabled(String)
    case missingAuthToken(String)
    case invalidEndpoint(String)
    case httpError(Int, String)
    case sessionExpired
    case rpcError(Int, String)
    case invalidResponse(String)
    case connectionFailed(String)

    var errorDescription: String? {
        switch self {
        case .serverNotFound(let id):
            return "MCP server '\(id)' was not found."
        case .serverDisabled(let name):
            return "MCP server '\(name)' is disabled."
        case .missingAuthToken(let name):
            return "MCP server '\(name)' requires an authentication token in Keychain."
        case .invalidEndpoint(let detail):
            return detail
        case .httpError(let status, let detail):
            return detail.isEmpty ? "MCP server returned HTTP \(status)." : "MCP HTTP \(status): \(detail)"
        case .sessionExpired:
            return "MCP session expired (HTTP 404)."
        case .rpcError(let code, let message):
            return "MCP JSON-RPC error (\(code)): \(message)"
        case .invalidResponse(let detail):
            return "Invalid MCP response: \(detail)"
        case .connectionFailed(let detail):
            return detail
        }
    }
}

// MARK: - MCP Discovery Result

struct LCMCPDiscoveryResult: Sendable {
    let sessionId: String?
    let tools: [LCMCPToolSpec]
    let resources: [LCMCPResourceSpec]
    let serverInfoName: String?
    let serverInfoVersion: String?

    init(
        sessionId: String?,
        tools: [LCMCPToolSpec],
        resources: [LCMCPResourceSpec],
        serverInfoName: String?,
        serverInfoVersion: String? = nil
    ) {
        self.sessionId = sessionId
        self.tools = tools
        self.resources = resources
        self.serverInfoName = serverInfoName
        self.serverInfoVersion = serverInfoVersion
    }
}

/// Internal Sendable wrapper for decoded JSON-RPC dictionaries crossing async/task boundaries.
private struct SendableJSONDict: @unchecked Sendable {
    let raw: [String: Any]
}

// MARK: - MCP Client Manager

@MainActor
@Observable
final class LCMCPClientManager {
    static let shared = LCMCPClientManager()

    nonisolated static let protocolVersion = "2025-06-18"
    private nonisolated static let userAgent = "LiveContainer-MCP/1.0"
    private nonisolated static let maxPaginationPages = 10
    private nonisolated static let maxToolsPerServer = 200
    private nonisolated static let maxResourcesPerServer = 200
    private nonisolated static let maxToolOutputChars = 40_000
    private nonisolated static let maxResponseBytes = 4 * 1024 * 1024
    private nonisolated static let maxControlResponseBytes = 65_536

    private(set) var servers: [LCMCPServerConfig] = []
    var webSearchConfig: LCWebSearchConfig = LCWebSearchConfig()
    private(set) var connectionStates: [String: LCMCPConnectionState] = [:]
    private(set) var discoveredToolsByServer: [String: [LCMCPToolSpec]] = [:]
    private(set) var discoveredResourcesByServer: [String: [LCMCPResourceSpec]] = [:]

    @ObservationIgnored
    private var sessionIdsByServer: [String: String] = [:]

    @ObservationIgnored
    private var inFlightConnectTasks: [String: Task<Void, Never>] = [:]

    @ObservationIgnored
    private var nextRequestID: Int = 1

    private nonisolated static var serversFileURL: URL {
        LCPath.agentDataPath.appendingPathComponent("mcp-servers.json")
    }

    private nonisolated static var webSearchConfigFileURL: URL {
        LCPath.agentDataPath.appendingPathComponent("web-search-config.json")
    }

    private init() {
        self.servers = Self.loadServersFromDisk()
        self.webSearchConfig = Self.loadWebSearchConfigFromDisk()
        for server in servers {
            connectionStates[server.id] = .disconnected
        }
    }

    // MARK: - Tool Name Identification

    nonisolated static func isMCPToolName(_ name: String) -> Bool {
        name.hasPrefix("mcp__")
            || name == "mcp_list_resources"
            || name == "mcp_read_resource"
            || name == "mcp_manage"
    }

    // MARK: - Server Lookup & Management Helpers

    func findServer(matching query: String) -> LCMCPServerConfig? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()

        if let byId = servers.first(where: { $0.id == trimmed }) {
            return byId
        }
        if let bySlug = servers.first(where: { $0.slug.lowercased() == lowered }) {
            return bySlug
        }
        if let byName = servers.first(where: { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lowered }) {
            return byName
        }

        let normalizedQueryURL = Self.normalizeComparableURL(trimmed)
        if let byURL = servers.first(where: { Self.normalizeComparableURL($0.url) == normalizedQueryURL }) {
            return byURL
        }
        return nil
    }

    func disconnectServer(id: String) {
        disconnect(serverId: id)
    }

    func restartServer(id: String) async {
        disconnect(serverId: id)
        guard let server = servers.first(where: { $0.id == id }), server.isEnabled else {
            return
        }
        await connectAndDiscover(serverId: id)
    }

    func refreshAllEnabled(forceReconnect: Bool = true) async {
        let targetIds = servers.filter(\.isEnabled).map(\.id)
        guard !targetIds.isEmpty else { return }

        await withTaskGroup(of: Void.self) { group in
            for serverId in targetIds {
                group.addTask {
                    if forceReconnect {
                        await LCMCPClientManager.shared.restartServer(id: serverId)
                    } else {
                        await LCMCPClientManager.shared.connectAndDiscover(serverId: serverId)
                    }
                }
            }
        }
    }

    private nonisolated static func normalizeComparableURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while s.count > 1 && s.hasSuffix("/") {
            s.removeLast()
        }
        return s
    }

    // MARK: - Server CRUD & Persistence

    func addServer(_ server: LCMCPServerConfig) {
        var normalized = server
        normalized.name = normalized.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.name.isEmpty {
            normalized.name = "MCP Server"
        }
        normalized.url = normalized.url.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.slug = uniqueSlug(for: normalized.slug.isEmpty ? normalized.name : normalized.slug, excludingId: normalized.id)
        normalized.customHeaderName = LCAgentKeychain.sanitizeHeaderName(normalized.customHeaderName, fallback: "X-API-Key")

        servers.append(normalized)
        connectionStates[normalized.id] = .disconnected
        saveServersToDisk()
    }

    func updateServer(_ server: LCMCPServerConfig) {
        guard let index = servers.firstIndex(where: { $0.id == server.id }) else {
            addServer(server)
            return
        }
        let previous = servers[index]
        var normalized = server
        normalized.name = normalized.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.name.isEmpty {
            normalized.name = previous.name
        }
        normalized.url = normalized.url.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.slug = uniqueSlug(for: normalized.slug.isEmpty ? normalized.name : normalized.slug, excludingId: normalized.id)
        normalized.customHeaderName = LCAgentKeychain.sanitizeHeaderName(normalized.customHeaderName, fallback: "X-API-Key")

        servers[index] = normalized
        saveServersToDisk()

        let endpointChanged = previous.url != normalized.url
            || previous.transport != normalized.transport
            || previous.authMode != normalized.authMode
            || previous.customHeaderName != normalized.customHeaderName
            || previous.slug != normalized.slug

        if !normalized.isEnabled || endpointChanged {
            inFlightConnectTasks.removeValue(forKey: normalized.id)?.cancel()
            sessionIdsByServer.removeValue(forKey: normalized.id)
            discoveredToolsByServer.removeValue(forKey: normalized.id)
            discoveredResourcesByServer.removeValue(forKey: normalized.id)
            connectionStates[normalized.id] = .disconnected
        }
    }

    func setServerEnabled(id: String, isEnabled: Bool) {
        guard let index = servers.firstIndex(where: { $0.id == id }) else { return }
        servers[index].isEnabled = isEnabled
        saveServersToDisk()
        if !isEnabled {
            disconnect(serverId: id)
        }
    }

    func deleteServer(id: String) {
        inFlightConnectTasks.removeValue(forKey: id)?.cancel()
        let oldServer = servers.first(where: { $0.id == id })
        let oldSession = sessionIdsByServer.removeValue(forKey: id)
        discoveredToolsByServer.removeValue(forKey: id)
        discoveredResourcesByServer.removeValue(forKey: id)
        connectionStates.removeValue(forKey: id)
        servers.removeAll { $0.id == id }

        if let oldServer, let oldSession {
            let token = LCAgentKeychain.loadMCPToken(for: id)
            Task.detached(priority: .utility) {
                await Self.sendBestEffortSessionDelete(server: oldServer, sessionId: oldSession, token: token)
            }
        }

        LCAgentKeychain.deleteMCPToken(for: id)
        saveServersToDisk()
    }

    func disconnect(serverId: String) {
        inFlightConnectTasks.removeValue(forKey: serverId)?.cancel()
        let server = servers.first(where: { $0.id == serverId })
        let oldSession = sessionIdsByServer.removeValue(forKey: serverId)
        discoveredToolsByServer.removeValue(forKey: serverId)
        discoveredResourcesByServer.removeValue(forKey: serverId)
        connectionStates[serverId] = .disconnected

        if let server, let oldSession {
            let token = LCAgentKeychain.loadMCPToken(for: serverId)
            Task.detached(priority: .utility) {
                await Self.sendBestEffortSessionDelete(server: server, sessionId: oldSession, token: token)
            }
        }
    }

    func updateWebSearchConfig(_ config: LCWebSearchConfig) {
        var clamped = config
        clamped.customBaseURL = clamped.customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        clamped.defaultMaxResults = min(max(1, clamped.defaultMaxResults), 15)
        webSearchConfig = clamped
        saveWebSearchConfigToDisk(clamped)
    }

    // MARK: - Connection & Discovery

    func connectAndDiscover(serverId: String) async {
        if let existingTask = inFlightConnectTasks[serverId] {
            await existingTask.value
            return
        }
        guard let server = servers.first(where: { $0.id == serverId }) else { return }
        guard server.isEnabled else {
            connectionStates[serverId] = .disconnected
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.inFlightConnectTasks.removeValue(forKey: serverId) }
            await self.performConnectAndDiscover(server: server)
        }
        inFlightConnectTasks[serverId] = task
        await task.value
    }

    private func performConnectAndDiscover(server: LCMCPServerConfig) async {
        let serverId = server.id
        connectionStates[serverId] = .connecting
        let token = LCAgentKeychain.loadMCPToken(for: server.id)

        do {
            let discovery = try await Self.performDiscovery(server: server, token: token)
            // Verify server still exists, wasn't cancelled/reconfigured, and remains enabled.
            guard !Task.isCancelled,
                  let current = servers.first(where: { $0.id == serverId && $0.isEnabled }),
                  current.url == server.url,
                  current.transport == server.transport,
                  current.authMode == server.authMode,
                  current.customHeaderName == server.customHeaderName else {
                if servers.contains(where: { $0.id == serverId }) {
                    connectionStates[serverId] = .disconnected
                }
                return
            }
            if let sid = discovery.sessionId {
                sessionIdsByServer[serverId] = sid
            } else {
                sessionIdsByServer.removeValue(forKey: serverId)
            }
            discoveredToolsByServer[serverId] = discovery.tools
            discoveredResourcesByServer[serverId] = discovery.resources
            connectionStates[serverId] = .connected(
                toolCount: discovery.tools.count,
                resourceCount: discovery.resources.count
            )
        } catch {
            guard !Task.isCancelled else { return }
            let scrubbed = Self.scrubErrorMessage(error.localizedDescription, token: token)
            discoveredToolsByServer.removeValue(forKey: serverId)
            discoveredResourcesByServer.removeValue(forKey: serverId)
            sessionIdsByServer.removeValue(forKey: serverId)
            if servers.contains(where: { $0.id == serverId }) {
                connectionStates[serverId] = .error(scrubbed)
            }
        }
    }

    func connectAllEnabled() async {
        let targets = servers.filter { server in
            guard server.isEnabled else { return false }
            switch connectionStates[server.id] {
            case .connected, .connecting:
                return false
            case .disconnected, .error, .none:
                return true
            }
        }
        guard !targets.isEmpty else { return }

        await withTaskGroup(of: Void.self) { group in
            for server in targets {
                let serverId = server.id
                group.addTask {
                    await LCMCPClientManager.shared.connectAndDiscover(serverId: serverId)
                }
            }
        }
    }

    /// Tests connectivity and discovers tools/resources for an arbitrary (possibly unsaved)
    /// server configuration using an optional live token override.
    func testConnection(
        config: LCMCPServerConfig,
        tokenOverride: String? = nil
    ) async -> Result<LCMCPDiscoveryResult, Error> {
        let resolvedToken: String? = {
            if let override = tokenOverride {
                let cleaned = LCAgentKeychain.sanitizeSecret(override)
                if !cleaned.isEmpty { return cleaned }
            }
            return LCAgentKeychain.loadMCPToken(for: config.id)
        }()

        do {
            let discovery = try await Self.performDiscovery(server: config, token: resolvedToken)
            return .success(discovery)
        } catch {
            let scrubbed = Self.scrubErrorMessage(error.localizedDescription, token: resolvedToken)
            return .failure(LCMCPClientError.connectionFailed(scrubbed))
        }
    }

    // MARK: - Tool Definitions & System Prompt Summary

    nonisolated static let mcpManageToolDefinition = LCAgentToolDefinition(
        name: "mcp_manage",
        description: "Manage Model Context Protocol (MCP) Streamable HTTP (2025-06-18) servers end-to-end: list configured servers, inspect a server's tools/resources, add/update/remove servers with Keychain-stored auth tokens (never echoed), enable/disable servers, test connectivity on saved or unsaved endpoints, restart/reconnect sessions cleanly, disconnect sessions, refresh all enabled servers concurrently, and list discovered `mcp__<slug>__<tool>` definitions.",
        inputSchema: [
            "type": .string("object"),
            "properties": .object([
                "action": .object([
                    "type": .string("string"),
                    "enum": .array([
                        .string("list"),
                        .string("get"),
                        .string("add"),
                        .string("update"),
                        .string("remove"),
                        .string("enable"),
                        .string("disable"),
                        .string("test"),
                        .string("restart"),
                        .string("reconnect"),
                        .string("disconnect"),
                        .string("refresh_all"),
                        .string("list_tools")
                    ]),
                    "description": .string("MCP server management action to execute.")
                ]),
                "server": .object([
                    "type": .string("string"),
                    "description": .string("Existing MCP server identifier (ID, slug, display name, or URL). Required for get, update, remove, enable, disable, restart, reconnect, disconnect; optional for test and list_tools.")
                ]),
                "name": .object([
                    "type": .string("string"),
                    "description": .string("Display name for 'add', 'update', or ad-hoc 'test'.")
                ]),
                "slug": .object([
                    "type": .string("string"),
                    "description": .string("Optional custom slug used in exposed tool names (`mcp__<slug>__<tool>`) for 'add' or 'update'.")
                ]),
                "url": .object([
                    "type": .string("string"),
                    "description": .string("MCP Streamable HTTP (2025-06-18) endpoint URL (https://, or LAN/localhost/Tailscale http://) for 'add', 'update', or ad-hoc 'test'.")
                ]),
                "auth_mode": .object([
                    "type": .string("string"),
                    "enum": .array([.string("none"), .string("bearer"), .string("custom_header")]),
                    "description": .string("Authentication mode: 'none', 'bearer', or 'custom_header'.")
                ]),
                "custom_header_name": .object([
                    "type": .string("string"),
                    "description": .string("Custom HTTP header name when auth_mode='custom_header' (default 'X-API-Key').")
                ]),
                "auth_token": .object([
                    "type": .string("string"),
                    "description": .string("Authentication token saved securely in Keychain for 'add'/'update' or used ephemerally for 'test'. Never echoed in output.")
                ]),
                "clear_token": .object([
                    "type": .string("boolean"),
                    "description": .string("Set true on 'update' to delete the stored Keychain token for this server.")
                ]),
                "is_enabled": .object([
                    "type": .string("boolean"),
                    "description": .string("Whether the server is enabled (default true for 'add').")
                ]),
                "auto_connect": .object([
                    "type": .string("boolean"),
                    "description": .string("Automatically connect and discover tools on 'add' or 'enable' (default true).")
                ]),
                "reconnect": .object([
                    "type": .string("boolean"),
                    "description": .string("Automatically restart/reconnect after 'update' when the server is enabled (default true).")
                ]),
                "enable_if_disabled": .object([
                    "type": .string("boolean"),
                    "description": .string("On 'restart'/'reconnect', enable the server first if it is currently disabled (default false).")
                ]),
                "force_reconnect": .object([
                    "type": .string("boolean"),
                    "description": .string("On 'refresh_all', tear down existing sessions before re-discovering (default true).")
                ]),
                "include_schema": .object([
                    "type": .string("boolean"),
                    "description": .string("Include full JSON input schemas in 'list_tools' output (default false).")
                ]),
                "confirm": .object([
                    "type": .string("boolean"),
                    "description": .string("Must be true for destructive 'remove' action.")
                ])
            ]),
            "required": .array([.string("action")])
        ],
        executionMode: .serialMutating,
        group: .core,
        deferLoading: false
    )

    func activeToolDefinitions() -> [LCAgentToolDefinition] {
        let enabledConnectedServers = servers
            .filter { $0.isEnabled && (connectionStates[$0.id]?.isConnected == true) }
            .sorted { lhs, rhs in
                if lhs.slug != rhs.slug { return lhs.slug < rhs.slug }
                return lhs.id < rhs.id
            }

        guard !enabledConnectedServers.isEmpty else { return [] }

        var definitions: [LCAgentToolDefinition] = []
        var hasAnyResources = false

        for server in enabledConnectedServers {
            let tools = (discoveredToolsByServer[server.id] ?? [])
                .sorted { $0.exposedName < $1.exposedName }
            for spec in tools {
                let prefix = "[MCP: \(server.name)] "
                let descBody = spec.description.trimmingCharacters(in: .whitespacesAndNewlines)
                let finalDesc = descBody.isEmpty
                    ? "\(prefix)Invoke MCP tool '\(spec.originalName)'."
                    : "\(prefix)\(descBody)"
                definitions.append(
                    LCAgentToolDefinition(
                        name: spec.exposedName,
                        description: finalDesc,
                        inputSchema: spec.inputSchema,
                        executionMode: .serialMutating,
                        group: .core,
                        deferLoading: false
                    )
                )
            }
            if let resources = discoveredResourcesByServer[server.id], !resources.isEmpty {
                hasAnyResources = true
            }
        }

        if hasAnyResources {
            definitions.append(
                LCAgentToolDefinition(
                    name: "mcp_list_resources",
                    description: "List available MCP resources across connected MCP servers (optionally filtered by server slug or name).",
                    inputSchema: [
                        "type": .string("object"),
                        "properties": .object([
                            "server": .object([
                                "type": .string("string"),
                                "description": .string("Optional MCP server slug, name, or ID filter.")
                            ])
                        ])
                    ],
                    executionMode: .parallelReadOnly,
                    group: .core,
                    deferLoading: false
                )
            )
            definitions.append(
                LCAgentToolDefinition(
                    name: "mcp_read_resource",
                    description: "Read the contents of a specific MCP resource by URI from a connected MCP server.",
                    inputSchema: [
                        "type": .string("object"),
                        "properties": .object([
                            "uri": .object([
                                "type": .string("string"),
                                "description": .string("Exact resource URI returned by mcp_list_resources.")
                            ]),
                            "server": .object([
                                "type": .string("string"),
                                "description": .string("Optional MCP server slug, name, or ID (required if multiple servers expose the same URI).")
                            ])
                        ]),
                        "required": .array([.string("uri")])
                    ],
                    executionMode: .parallelReadOnly,
                    group: .core,
                    deferLoading: false
                )
            )
        }

        return definitions
    }

    func connectedSummaryForPrompt() -> String? {
        guard !servers.isEmpty else { return nil }

        let sortedServers = servers.sorted { lhs, rhs in
            if lhs.slug != rhs.slug { return lhs.slug < rhs.slug }
            return lhs.id < rhs.id
        }
        let connectedCount = sortedServers.filter { $0.isEnabled && (connectionStates[$0.id]?.isConnected == true) }.count

        var lines: [String] = [
            "Configured MCP Servers (\(connectedCount) connected / \(sortedServers.count) total):"
        ]
        var totalResources = 0

        for server in sortedServers {
            let state = connectionStates[server.id] ?? .disconnected
            if !server.isEnabled {
                lines.append("- \(server.name) (slug=\(server.slug), \(server.transport.shortLabel)): disabled")
                continue
            }

            switch state {
            case .connected:
                let tools = discoveredToolsByServer[server.id] ?? []
                let resources = discoveredResourcesByServer[server.id] ?? []
                totalResources += resources.count
                let toolNames = tools.prefix(12).map(\.exposedName).joined(separator: ", ")
                let suffix = tools.count > 12 ? " (+\(tools.count - 12) more)" : ""
                var line = "- \(server.name) (slug=\(server.slug), \(server.transport.shortLabel)): connected — \(tools.count) tool(s)"
                if !resources.isEmpty {
                    line += ", \(resources.count) resource(s)"
                }
                if !toolNames.isEmpty {
                    line += " (\(toolNames)\(suffix))"
                }
                lines.append(line)

            case .connecting:
                lines.append("- \(server.name) (slug=\(server.slug), \(server.transport.shortLabel)): connecting…")

            case .disconnected:
                lines.append("- \(server.name) (slug=\(server.slug), \(server.transport.shortLabel)): disconnected (use `mcp_manage` with action='restart' or 'refresh_all' to connect)")

            case .error(let rawMessage):
                let scrubbed = LCAgentKeychain.scrubSecrets(from: rawMessage)
                lines.append("- \(server.name) (slug=\(server.slug), \(server.transport.shortLabel)): error — \(scrubbed)")
            }
        }

        if totalResources > 0 {
            lines.append("Use `mcp_list_resources` and `mcp_read_resource` to browse and read exposed MCP resources.")
        }
        lines.append("Use `mcp_manage` to add, update, test, enable/disable, restart, or refresh MCP servers.")
        return lines.joined(separator: "\n")
    }

    // MARK: - Tool Execution

    func executeToolCall(_ call: LCAgentToolCall) async -> LCAgentToolExecutionOutcome {
        let args = call.decodedArguments() ?? [:]

        if call.name == "mcp_manage" {
            return await executeMCPManage(args: args)
        }
        if call.name == "mcp_list_resources" {
            return executeListResources(args: args)
        }
        if call.name == "mcp_read_resource" {
            return await executeReadResource(args: args)
        }

        // Locate matching discovered MCP tool across enabled servers.
        guard let (server, spec) = findToolSpec(exposedName: call.name) else {
            return LCAgentToolExecutionOutcome(
                content: "MCP tool '\(call.name)' is not currently available from any enabled connected MCP server.",
                isError: true
            )
        }

        guard server.isEnabled else {
            return LCAgentToolExecutionOutcome(
                content: "MCP server '\(server.name)' is disabled.",
                isError: true
            )
        }

        if !(connectionStates[server.id]?.isConnected ?? false) {
            await connectAndDiscover(serverId: server.id)
            guard connectionStates[server.id]?.isConnected == true else {
                let errText = connectionStates[server.id]?.errorMessage ?? "Unable to connect."
                return LCAgentToolExecutionOutcome(
                    content: LCAgentKeychain.scrubSecrets(from: "Failed to reconnect MCP server '\(server.name)': \(errText)"),
                    isError: true
                )
            }
        }

        let token = LCAgentKeychain.loadMCPToken(for: server.id)
        let currentSessionId = sessionIdsByServer[server.id]
        let reqID = allocateRequestID()

        let paramsValue: [String: LCJSONValue] = [
            "name": .string(spec.originalName),
            "arguments": .object(args)
        ]

        do {
            let (responseBox, updatedSessionId) = try await Self.callRPCMethod(
                server: server,
                token: token,
                sessionId: currentSessionId,
                requestID: reqID,
                method: "tools/call",
                params: paramsValue
            )
            if let updatedSessionId {
                sessionIdsByServer[server.id] = updatedSessionId
            }
            return Self.parseToolCallResult(responseBox.raw, toolName: spec.exposedName, serverName: server.name)
        } catch LCMCPClientError.sessionExpired {
            // Re-initialize once when the remote server expires an Mcp-Session-Id.
            sessionIdsByServer.removeValue(forKey: server.id)
            await connectAndDiscover(serverId: server.id)
            guard connectionStates[server.id]?.isConnected == true else {
                return LCAgentToolExecutionOutcome(
                    content: "MCP session expired for '\(server.name)' and automatic reconnection failed.",
                    isError: true
                )
            }
            do {
                let retryID = allocateRequestID()
                let (retryBox, retrySessionId) = try await Self.callRPCMethod(
                    server: server,
                    token: token,
                    sessionId: sessionIdsByServer[server.id],
                    requestID: retryID,
                    method: "tools/call",
                    params: paramsValue
                )
                if let retrySessionId {
                    sessionIdsByServer[server.id] = retrySessionId
                }
                return Self.parseToolCallResult(retryBox.raw, toolName: spec.exposedName, serverName: server.name)
            } catch {
                return LCAgentToolExecutionOutcome(
                    content: LCAgentKeychain.scrubSecrets(from: "MCP tool '\(spec.exposedName)' failed after reconnect: \(error.localizedDescription)"),
                    isError: true
                )
            }
        } catch {
            return LCAgentToolExecutionOutcome(
                content: LCAgentKeychain.scrubSecrets(from: "MCP tool '\(spec.exposedName)' failed: \(error.localizedDescription)"),
                isError: true
            )
        }
    }

    private func executeMCPManage(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = (args["action"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !action.isEmpty else {
            return LCAgentToolExecutionOutcome(
                content: "Missing required parameter 'action' for mcp_manage.",
                isError: true
            )
        }

        switch action {
        case "list":
            return executeMCPManageList()

        case "get":
            let query = trimmedMCPArg(args, "server")
            guard !query.isEmpty else {
                return mcpError("Missing required parameter 'server' for mcp_manage(action: 'get').")
            }
            guard let server = findServer(matching: query) else {
                return mcpError(serverNotFoundMessage(query: query))
            }
            return LCAgentToolExecutionOutcome(
                content: LCAgentKeychain.scrubSecrets(from: formatServerDetails(server, includeInventory: true))
            )

        case "add":
            return await executeMCPManageAdd(args: args)

        case "update":
            return await executeMCPManageUpdate(args: args)

        case "remove":
            guard args["confirm"]?.boolValue == true else {
                return mcpError("Removing an MCP server deletes its configuration and Keychain token and requires explicit confirm=true.")
            }
            let query = trimmedMCPArg(args, "server")
            guard !query.isEmpty else {
                return mcpError("Missing required parameter 'server' for mcp_manage(action: 'remove').")
            }
            guard let server = findServer(matching: query) else {
                return mcpError(serverNotFoundMessage(query: query))
            }
            let removedName = server.name
            let removedSlug = server.slug
            let removedId = server.id
            deleteServer(id: removedId)
            return LCAgentToolExecutionOutcome(
                content: LCAgentKeychain.scrubSecrets(from: """
                Removed MCP server '\(removedName)' (slug=\(removedSlug), id=\(removedId)):
                - session_closed: true
                - keychain_token_deleted: true
                - remaining_servers: \(servers.count)
                """)
            )

        case "enable":
            let query = trimmedMCPArg(args, "server")
            guard !query.isEmpty else {
                return mcpError("Missing required parameter 'server' for mcp_manage(action: 'enable').")
            }
            guard let server = findServer(matching: query) else {
                return mcpError(serverNotFoundMessage(query: query))
            }
            let autoConnect = args["auto_connect"]?.boolValue ?? true
            setServerEnabled(id: server.id, isEnabled: true)
            if autoConnect {
                await connectAndDiscover(serverId: server.id)
            }
            let refreshed = servers.first(where: { $0.id == server.id }) ?? server
            var out = "Enabled MCP server '\(refreshed.name)':\n" + formatServerDetails(refreshed, includeInventory: false)
            if connectionStates[refreshed.id]?.isConnected == true,
               let tools = discoveredToolsByServer[refreshed.id], !tools.isEmpty {
                out += "\nNote: Discovered tools (`mcp__\(refreshed.slug)__*`) are automatically available on the next turn."
            }
            let failed = autoConnect && (connectionStates[refreshed.id]?.errorMessage != nil)
            return LCAgentToolExecutionOutcome(
                content: LCAgentKeychain.scrubSecrets(from: out),
                isError: failed
            )

        case "disable":
            let query = trimmedMCPArg(args, "server")
            guard !query.isEmpty else {
                return mcpError("Missing required parameter 'server' for mcp_manage(action: 'disable').")
            }
            guard let server = findServer(matching: query) else {
                return mcpError(serverNotFoundMessage(query: query))
            }
            setServerEnabled(id: server.id, isEnabled: false)
            let refreshed = servers.first(where: { $0.id == server.id }) ?? server
            return LCAgentToolExecutionOutcome(
                content: LCAgentKeychain.scrubSecrets(from: "Disabled and disconnected MCP server '\(refreshed.name)':\n" + formatServerDetails(refreshed, includeInventory: false))
            )

        case "test":
            return await executeMCPManageTest(args: args)

        case "restart", "reconnect":
            let query = trimmedMCPArg(args, "server")
            guard !query.isEmpty else {
                return mcpError("Missing required parameter 'server' for mcp_manage(action: '\(action)').")
            }
            guard let server = findServer(matching: query) else {
                return mcpError(serverNotFoundMessage(query: query))
            }
            if !server.isEnabled {
                if args["enable_if_disabled"]?.boolValue == true {
                    setServerEnabled(id: server.id, isEnabled: true)
                } else {
                    return mcpError("MCP server '\(server.name)' (slug=\(server.slug)) is currently disabled. Pass enable_if_disabled=true or call mcp_manage(action: 'enable', server: '\(server.slug)').")
                }
            }
            await restartServer(id: server.id)
            let refreshed = servers.first(where: { $0.id == server.id }) ?? server
            var out = "Restarted MCP server '\(refreshed.name)':\n" + formatServerDetails(refreshed, includeInventory: false)
            if connectionStates[refreshed.id]?.isConnected == true,
               let tools = discoveredToolsByServer[refreshed.id], !tools.isEmpty {
                out += "\nNote: Discovered tools (`mcp__\(refreshed.slug)__*`) are automatically available on the next turn."
            }
            let failed = connectionStates[refreshed.id]?.errorMessage != nil
            return LCAgentToolExecutionOutcome(
                content: LCAgentKeychain.scrubSecrets(from: out),
                isError: failed
            )

        case "disconnect":
            let query = trimmedMCPArg(args, "server")
            guard !query.isEmpty else {
                return mcpError("Missing required parameter 'server' for mcp_manage(action: 'disconnect').")
            }
            guard let server = findServer(matching: query) else {
                return mcpError(serverNotFoundMessage(query: query))
            }
            disconnectServer(id: server.id)
            return LCAgentToolExecutionOutcome(
                content: LCAgentKeychain.scrubSecrets(from: """
                Disconnected MCP server '\(server.name)' (slug=\(server.slug), id=\(server.id)).
                - state: disconnected
                - is_enabled: \(server.isEnabled)
                """)
            )

        case "refresh_all":
            let forceReconnect = args["force_reconnect"]?.boolValue ?? true
            let enabledCount = servers.filter(\.isEnabled).count
            if enabledCount == 0 {
                return LCAgentToolExecutionOutcome(
                    content: servers.isEmpty
                        ? "No MCP servers are configured. Use mcp_manage(action: 'add', ...) to add one."
                        : "No enabled MCP servers to refresh (\(servers.count) disabled server(s) configured)."
                )
            }
            await refreshAllEnabled(forceReconnect: forceReconnect)
            let sorted = servers.sorted { lhs, rhs in
                if lhs.slug != rhs.slug { return lhs.slug < rhs.slug }
                return lhs.id < rhs.id
            }
            var lines: [String] = [
                "Refreshed \(enabledCount) enabled MCP server(s) (force_reconnect=\(forceReconnect)):"
            ]
            var totalTools = 0
            for server in sorted {
                let state = connectionStates[server.id] ?? .disconnected
                let toolsCount = discoveredToolsByServer[server.id]?.count ?? 0
                let resourcesCount = discoveredResourcesByServer[server.id]?.count ?? 0
                totalTools += toolsCount
                let statusLabel = formatStateLine(server: server, state: state)
                lines.append("- \(server.name) (slug=\(server.slug)): \(statusLabel) | tools=\(toolsCount), resources=\(resourcesCount)")
            }
            if totalTools > 0 {
                lines.append("Note: Discovered MCP tools are automatically available on the next turn.")
            }
            return LCAgentToolExecutionOutcome(
                content: LCAgentKeychain.scrubSecrets(from: lines.joined(separator: "\n"))
            )

        case "list_tools":
            return executeMCPManageListTools(args: args)

        default:
            return mcpError("Unknown mcp_manage action '\(action)'. Allowed: list, get, add, update, remove, enable, disable, test, restart, reconnect, disconnect, refresh_all, list_tools.")
        }
    }

    private func executeMCPManageList() -> LCAgentToolExecutionOutcome {
        if servers.isEmpty {
            return LCAgentToolExecutionOutcome(
                content: "No MCP servers are currently configured. Use mcp_manage(action: 'add', name: ..., url: ...) to add a Streamable HTTP (2025-06-18) MCP server."
            )
        }
        let sorted = servers.sorted { lhs, rhs in
            if lhs.slug != rhs.slug { return lhs.slug < rhs.slug }
            return lhs.id < rhs.id
        }
        var lines: [String] = ["Configured MCP Servers (\(sorted.count)):"]
        for server in sorted {
            lines.append("")
            lines.append(formatServerDetails(server, includeInventory: false))
        }
        return LCAgentToolExecutionOutcome(
            content: LCAgentKeychain.scrubSecrets(from: lines.joined(separator: "\n"))
        )
    }

    private func executeMCPManageAdd(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let name = trimmedMCPArg(args, "name")
        guard !name.isEmpty else {
            return mcpError("Missing required parameter 'name' for mcp_manage(action: 'add').")
        }
        let rawURL = trimmedMCPArg(args, "url")
        guard !rawURL.isEmpty else {
            return mcpError("Missing required parameter 'url' for mcp_manage(action: 'add').")
        }

        let validatedURL: URL
        do {
            validatedURL = try LCAgentWebTools.validateSafeExternalURL(rawURL)
        } catch {
            return mcpError("Invalid MCP endpoint URL: \(error.localizedDescription)")
        }

        let rawToken = args["auth_token"]?.stringValue
        let cleanedToken = rawToken.map { LCAgentKeychain.sanitizeSecret($0) } ?? ""
        let rawHeaderName = trimmedMCPArg(args, "custom_header_name")

        let authMode: LCMCPAuthMode
        let authModeRaw = trimmedMCPArg(args, "auth_mode").lowercased()
        if authModeRaw.isEmpty {
            if !cleanedToken.isEmpty {
                authMode = rawHeaderName.isEmpty ? .bearer : .customHeader
            } else {
                authMode = .none
            }
        } else if let parsed = parseMCPAuthMode(authModeRaw) {
            authMode = parsed
        } else {
            return mcpError("Invalid auth_mode '\(authModeRaw)'. Allowed: none, bearer, custom_header.")
        }

        let headerName = LCAgentKeychain.sanitizeHeaderName(
            rawHeaderName.isEmpty ? "X-API-Key" : rawHeaderName,
            fallback: "X-API-Key"
        )
        let customSlug = trimmedMCPArg(args, "slug")
        let isEnabled = args["is_enabled"]?.boolValue ?? true
        let autoConnect = args["auto_connect"]?.boolValue ?? true

        let newConfig = LCMCPServerConfig(
            name: name,
            slug: customSlug.isEmpty ? nil : customSlug,
            url: validatedURL.absoluteString,
            transport: .streamableHTTP,
            authMode: authMode,
            customHeaderName: headerName,
            isEnabled: isEnabled
        )

        if !cleanedToken.isEmpty {
            do {
                try LCAgentKeychain.saveMCPToken(cleanedToken, for: newConfig.id)
            } catch {
                return LCAgentToolExecutionOutcome(
                    content: Self.scrubErrorMessage("Failed to save MCP auth token to Keychain: \(error.localizedDescription)", token: rawToken),
                    isError: true
                )
            }
        }

        addServer(newConfig)
        guard let saved = servers.first(where: { $0.id == newConfig.id }) else {
            return mcpError("Failed to persist newly added MCP server '\(name)'.")
        }

        if saved.isEnabled && autoConnect {
            await connectAndDiscover(serverId: saved.id)
        }

        let refreshed = servers.first(where: { $0.id == saved.id }) ?? saved
        var out = "Added MCP server '\(refreshed.name)':\n" + formatServerDetails(refreshed, includeInventory: false)
        if connectionStates[refreshed.id]?.isConnected == true {
            let toolCount = discoveredToolsByServer[refreshed.id]?.count ?? 0
            if toolCount > 0 {
                out += "\nNote: \(toolCount) discovered tool(s) (`mcp__\(refreshed.slug)__*`) are automatically available on the next turn."
            }
        }
        return LCAgentToolExecutionOutcome(
            content: LCAgentKeychain.scrubSecrets(from: out),
            isError: false
        )
    }

    private func executeMCPManageUpdate(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let query = trimmedMCPArg(args, "server")
        guard !query.isEmpty else {
            return mcpError("Missing required parameter 'server' for mcp_manage(action: 'update').")
        }
        guard var updated = findServer(matching: query) else {
            return mcpError(serverNotFoundMessage(query: query))
        }

        var didMutate = false

        if let newName = nonEmptyMCPArg(args, "name") {
            updated.name = newName
            didMutate = true
        }
        if let newSlug = nonEmptyMCPArg(args, "slug") {
            updated.slug = newSlug
            didMutate = true
        }
        if let rawURL = nonEmptyMCPArg(args, "url") {
            do {
                let validated = try LCAgentWebTools.validateSafeExternalURL(rawURL)
                updated.url = validated.absoluteString
                didMutate = true
            } catch {
                return mcpError("Invalid MCP endpoint URL: \(error.localizedDescription)")
            }
        }
        if let authModeRaw = nonEmptyMCPArg(args, "auth_mode") {
            guard let parsed = parseMCPAuthMode(authModeRaw.lowercased()) else {
                return mcpError("Invalid auth_mode '\(authModeRaw)'. Allowed: none, bearer, custom_header.")
            }
            updated.authMode = parsed
            didMutate = true
        }
        if let rawHeader = nonEmptyMCPArg(args, "custom_header_name") {
            updated.customHeaderName = LCAgentKeychain.sanitizeHeaderName(rawHeader, fallback: "X-API-Key")
            didMutate = true
        }
        if let enabledVal = args["is_enabled"]?.boolValue {
            updated.isEnabled = enabledVal
            didMutate = true
        }

        let clearToken = args["clear_token"]?.boolValue == true
        let rawToken = args["auth_token"]?.stringValue
        let cleanedToken = rawToken.map { LCAgentKeychain.sanitizeSecret($0) } ?? ""
        if clearToken {
            LCAgentKeychain.deleteMCPToken(for: updated.id)
            didMutate = true
        } else if !cleanedToken.isEmpty {
            do {
                try LCAgentKeychain.saveMCPToken(cleanedToken, for: updated.id)
                didMutate = true
            } catch {
                return LCAgentToolExecutionOutcome(
                    content: Self.scrubErrorMessage("Failed to update MCP auth token in Keychain: \(error.localizedDescription)", token: rawToken),
                    isError: true
                )
            }
        }

        guard didMutate else {
            return mcpError("No updatable fields supplied for mcp_manage(action: 'update'). Supply any of: name, slug, url, auth_mode, custom_header_name, auth_token, clear_token, is_enabled.")
        }

        updateServer(updated)
        guard let saved = servers.first(where: { $0.id == updated.id }) else {
            return mcpError("MCP server '\(updated.id)' was removed during update.")
        }

        let shouldReconnect = args["reconnect"]?.boolValue ?? true
        if !saved.isEnabled {
            disconnectServer(id: saved.id)
        } else if shouldReconnect {
            await restartServer(id: saved.id)
        }

        let refreshed = servers.first(where: { $0.id == saved.id }) ?? saved
        var out = "Updated MCP server '\(refreshed.name)':\n" + formatServerDetails(refreshed, includeInventory: false)
        if connectionStates[refreshed.id]?.isConnected == true {
            let toolCount = discoveredToolsByServer[refreshed.id]?.count ?? 0
            if toolCount > 0 {
                out += "\nNote: \(toolCount) discovered tool(s) (`mcp__\(refreshed.slug)__*`) are automatically available on the next turn."
            }
        }
        return LCAgentToolExecutionOutcome(
            content: LCAgentKeychain.scrubSecrets(from: out),
            isError: false
        )
    }

    private func executeMCPManageTest(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let serverQuery = trimmedMCPArg(args, "server")
        let rawURL = trimmedMCPArg(args, "url")
        let rawToken = args["auth_token"]?.stringValue
        let authModeRaw = trimmedMCPArg(args, "auth_mode").lowercased()
        let rawHeaderName = trimmedMCPArg(args, "custom_header_name")

        var targetConfig: LCMCPServerConfig
        if !serverQuery.isEmpty {
            guard let existing = findServer(matching: serverQuery) else {
                return mcpError(serverNotFoundMessage(query: serverQuery))
            }
            targetConfig = existing
            if !rawURL.isEmpty {
                do {
                    let validated = try LCAgentWebTools.validateSafeExternalURL(rawURL)
                    targetConfig.url = validated.absoluteString
                } catch {
                    return LCAgentToolExecutionOutcome(
                        content: Self.scrubErrorMessage("Invalid MCP endpoint URL: \(error.localizedDescription)", token: rawToken),
                        isError: true
                    )
                }
            }
            if !authModeRaw.isEmpty {
                guard let parsed = parseMCPAuthMode(authModeRaw) else {
                    return mcpError("Invalid auth_mode '\(authModeRaw)'. Allowed: none, bearer, custom_header.")
                }
                targetConfig.authMode = parsed
            }
            if !rawHeaderName.isEmpty {
                targetConfig.customHeaderName = LCAgentKeychain.sanitizeHeaderName(rawHeaderName, fallback: "X-API-Key")
            }
        } else if !rawURL.isEmpty {
            let validatedURL: URL
            do {
                validatedURL = try LCAgentWebTools.validateSafeExternalURL(rawURL)
            } catch {
                return LCAgentToolExecutionOutcome(
                    content: Self.scrubErrorMessage("Invalid MCP endpoint URL: \(error.localizedDescription)", token: rawToken),
                    isError: true
                )
            }
            let cleanedToken = rawToken.map { LCAgentKeychain.sanitizeSecret($0) } ?? ""
            let authMode: LCMCPAuthMode
            if authModeRaw.isEmpty {
                if !cleanedToken.isEmpty {
                    authMode = rawHeaderName.isEmpty ? .bearer : .customHeader
                } else {
                    authMode = .none
                }
            } else if let parsed = parseMCPAuthMode(authModeRaw) {
                authMode = parsed
            } else {
                return mcpError("Invalid auth_mode '\(authModeRaw)'. Allowed: none, bearer, custom_header.")
            }
            let adHocName = nonEmptyMCPArg(args, "name") ?? "Ad-hoc MCP Server"
            let headerName = LCAgentKeychain.sanitizeHeaderName(
                rawHeaderName.isEmpty ? "X-API-Key" : rawHeaderName,
                fallback: "X-API-Key"
            )
            targetConfig = LCMCPServerConfig(
                id: "adhoc-\(UUID().uuidString)",
                name: adHocName,
                url: validatedURL.absoluteString,
                transport: .streamableHTTP,
                authMode: authMode,
                customHeaderName: headerName,
                isEnabled: true
            )
        } else {
            return mcpError("mcp_manage(action: 'test') requires either 'server' (existing server) or 'url' (ad-hoc endpoint).")
        }

        let result = await testConnection(config: targetConfig, tokenOverride: rawToken)
        switch result {
        case .success(let discovery):
            var lines: [String] = [
                "MCP Connection Test Succeeded:",
                "- target: \(targetConfig.name) (\(targetConfig.url))",
                "- transport: \(targetConfig.transport.displayName)"
            ]
            if let serverName = discovery.serverInfoName, !serverName.isEmpty {
                if let version = discovery.serverInfoVersion, !version.isEmpty {
                    lines.append("- server_info: \(serverName) v\(version)")
                } else {
                    lines.append("- server_info: \(serverName)")
                }
            }
            lines.append("- session_established: \(discovery.sessionId != nil)")
            lines.append("- discovered_tools: \(discovery.tools.count)")
            lines.append("- discovered_resources: \(discovery.resources.count)")
            if !discovery.tools.isEmpty {
                let sample = discovery.tools.prefix(15).map(\.originalName).joined(separator: ", ")
                let suffix = discovery.tools.count > 15 ? " (+\(discovery.tools.count - 15) more)" : ""
                lines.append("- sample_tools: \(sample)\(suffix)")
            }
            if !discovery.resources.isEmpty {
                let sample = discovery.resources.prefix(10).map(\.uri).joined(separator: ", ")
                let suffix = discovery.resources.count > 10 ? " (+\(discovery.resources.count - 10) more)" : ""
                lines.append("- sample_resources: \(sample)\(suffix)")
            }
            return LCAgentToolExecutionOutcome(
                content: Self.scrubErrorMessage(lines.joined(separator: "\n"), token: rawToken),
                isError: false
            )

        case .failure(let error):
            return LCAgentToolExecutionOutcome(
                content: Self.scrubErrorMessage("MCP connection test failed for '\(targetConfig.name)' (\(targetConfig.url)): \(error.localizedDescription)", token: rawToken),
                isError: true
            )
        }
    }

    private func executeMCPManageListTools(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let serverFilter = trimmedMCPArg(args, "server")
        let includeSchema = args["include_schema"]?.boolValue ?? false

        let targetServers: [LCMCPServerConfig]
        if !serverFilter.isEmpty {
            guard let matched = findServer(matching: serverFilter) else {
                return mcpError(serverNotFoundMessage(query: serverFilter))
            }
            targetServers = [matched]
        } else {
            targetServers = servers.sorted { lhs, rhs in
                if lhs.slug != rhs.slug { return lhs.slug < rhs.slug }
                return lhs.id < rhs.id
            }
        }

        if targetServers.isEmpty {
            return LCAgentToolExecutionOutcome(
                content: "No MCP servers are configured."
            )
        }

        var lines: [String] = []
        var totalTools = 0
        for server in targetServers {
            let tools = (discoveredToolsByServer[server.id] ?? []).sorted { $0.exposedName < $1.exposedName }
            let state = connectionStates[server.id] ?? .disconnected
            lines.append("## \(server.name) (slug=\(server.slug), state=\(formatStateLine(server: server, state: state))) — \(tools.count) tool(s)")
            if tools.isEmpty {
                lines.append("  (no discovered tools)")
                continue
            }
            for spec in tools {
                totalTools += 1
                let desc = spec.description.trimmingCharacters(in: .whitespacesAndNewlines)
                if desc.isEmpty {
                    lines.append("- `\(spec.exposedName)` (original: `\(spec.originalName)`)")
                } else {
                    let compactDesc = desc.replacingOccurrences(of: "\n", with: " ")
                    lines.append("- `\(spec.exposedName)` (original: `\(spec.originalName)`) — \(compactDesc)")
                }
                if includeSchema {
                    let foundationSchema = spec.inputSchema.mapValues { $0.toFoundationObject() }
                    if let data = try? JSONSerialization.data(withJSONObject: foundationSchema, options: [.prettyPrinted, .sortedKeys]),
                       let json = String(data: data, encoding: .utf8) {
                        lines.append("  schema: \(json)")
                    }
                }
            }
        }

        if totalTools == 0 && serverFilter.isEmpty {
            lines.append("")
            lines.append("Tip: Use mcp_manage(action: 'refresh_all') or mcp_manage(action: 'restart', server: '<slug>') to connect enabled servers and discover their tools.")
        }

        let combined = Self.truncateText(
            LCAgentKeychain.scrubSecrets(from: lines.joined(separator: "\n")),
            limit: Self.maxToolOutputChars
        )
        return LCAgentToolExecutionOutcome(content: combined)
    }

    private func formatServerDetails(_ server: LCMCPServerConfig, includeInventory: Bool) -> String {
        let state = connectionStates[server.id] ?? .disconnected
        let tools = (discoveredToolsByServer[server.id] ?? []).sorted { $0.exposedName < $1.exposedName }
        let resources = discoveredResourcesByServer[server.id] ?? []
        let hasToken = LCAgentKeychain.hasMCPToken(for: server.id)
        let maskedToken = LCAgentKeychain.maskedMCPTokenPreview(for: server.id) ?? "(none)"

        var lines: [String] = [
            "- id: \(server.id)",
            "- name: \(server.name)",
            "- slug: \(server.slug)",
            "- url: \(server.url)",
            "- transport: \(server.transport.rawValue) (\(server.transport.shortLabel))",
            "- auth_mode: \(server.authMode.rawValue)",
            "- custom_header_name: \(server.customHeaderName)",
            "- is_enabled: \(server.isEnabled)",
            "- state: \(formatStateTag(server: server, state: state))"
        ]
        if let err = state.errorMessage {
            lines.append("- error: \(LCAgentKeychain.scrubSecrets(from: err))")
        }
        lines.append("- tool_count: \(tools.count)")
        lines.append("- resource_count: \(resources.count)")
        lines.append("- has_token: \(hasToken)")
        lines.append("- masked_token: \(maskedToken)")

        if includeInventory {
            lines.append("")
            lines.append("Discovered Tools (\(tools.count)):")
            if tools.isEmpty {
                lines.append("  (none)")
            } else {
                for spec in tools {
                    let desc = spec.description.trimmingCharacters(in: .whitespacesAndNewlines)
                        .replacingOccurrences(of: "\n", with: " ")
                    if desc.isEmpty {
                        lines.append("  • \(spec.exposedName) [original: \(spec.originalName)]")
                    } else {
                        lines.append("  • \(spec.exposedName) [original: \(spec.originalName)] — \(desc)")
                    }
                }
            }

            lines.append("")
            lines.append("Discovered Resources (\(resources.count)):")
            if resources.isEmpty {
                lines.append("  (none)")
            } else {
                for res in resources {
                    let mime = (res.mimeType?.isEmpty == false) ? " (\(res.mimeType!))" : ""
                    lines.append("  • \(res.name)\(mime) | uri: \(res.uri)")
                }
            }
        }

        return lines.joined(separator: "\n")
    }

    private func formatStateTag(server: LCMCPServerConfig, state: LCMCPConnectionState) -> String {
        if !server.isEnabled { return "disabled" }
        switch state {
        case .disconnected: return "disconnected"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .error: return "error"
        }
    }

    private func formatStateLine(server: LCMCPServerConfig, state: LCMCPConnectionState) -> String {
        if !server.isEnabled { return "disabled" }
        switch state {
        case .disconnected: return "disconnected"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .error(let msg): return "error (\(LCAgentKeychain.scrubSecrets(from: msg)))"
        }
    }

    private func parseMCPAuthMode(_ raw: String) -> LCMCPAuthMode? {
        switch raw {
        case "none": return LCMCPAuthMode.none
        case "bearer": return .bearer
        case "custom_header", "customheader", "custom-header": return .customHeader
        default: return nil
        }
    }

    private func serverNotFoundMessage(query: String) -> String {
        if servers.isEmpty {
            return "MCP server '\(query)' was not found — no MCP servers are configured yet."
        }
        let available = servers.map { "\($0.name) (slug=\($0.slug), id=\($0.id))" }.joined(separator: ", ")
        return "MCP server '\(query)' was not found. Configured servers: \(available)."
    }

    private func trimmedMCPArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func nonEmptyMCPArg(_ args: [String: LCJSONValue], _ key: String) -> String? {
        let val = trimmedMCPArg(args, key)
        return val.isEmpty ? nil : val
    }

    private func mcpError(_ message: String) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(
            content: LCAgentKeychain.scrubSecrets(from: message),
            isError: true
        )
    }

    private func executeListResources(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let serverFilter = (args["server"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let matchingServers = servers.filter { server in
            guard server.isEnabled, connectionStates[server.id]?.isConnected == true else { return false }
            if serverFilter.isEmpty { return true }
            return server.slug.lowercased() == serverFilter
                || server.name.lowercased() == serverFilter
                || server.id.lowercased() == serverFilter
        }

        if matchingServers.isEmpty {
            return LCAgentToolExecutionOutcome(
                content: serverFilter.isEmpty
                    ? "No connected MCP servers are currently available."
                    : "No connected MCP server matched '\(serverFilter)'."
            )
        }

        var lines: [String] = []
        var total = 0
        for server in matchingServers {
            let resources = discoveredResourcesByServer[server.id] ?? []
            if resources.isEmpty { continue }
            lines.append("## \(server.name) (\(server.slug)) — \(resources.count) resource(s)")
            for res in resources {
                total += 1
                var entry = "- \(res.name) | uri: \(res.uri)"
                if let mime = res.mimeType, !mime.isEmpty {
                    entry += " | mime: \(mime)"
                }
                if !res.description.isEmpty {
                    entry += "\n  \(res.description)"
                }
                lines.append(entry)
            }
        }

        if total == 0 {
            return LCAgentToolExecutionOutcome(content: "Connected MCP servers exposed 0 resources.")
        }
        return LCAgentToolExecutionOutcome(
            content: LCAgentKeychain.scrubSecrets(from: lines.joined(separator: "\n"))
        )
    }

    private func executeReadResource(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let uri = (args["uri"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uri.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'uri'.", isError: true)
        }

        let serverFilter = (args["server"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let targetServer: LCMCPServerConfig? = {
            let connected = servers.filter { $0.isEnabled && connectionStates[$0.id]?.isConnected == true }
            if !serverFilter.isEmpty {
                return connected.first {
                    $0.slug.lowercased() == serverFilter
                        || $0.name.lowercased() == serverFilter
                        || $0.id.lowercased() == serverFilter
                }
            }
            if let exact = connected.first(where: { server in
                (discoveredResourcesByServer[server.id] ?? []).contains(where: { $0.uri == uri })
            }) {
                return exact
            }
            return connected.first
        }()

        guard let server = targetServer else {
            return LCAgentToolExecutionOutcome(
                content: "Could not find a connected MCP server for resource '\(uri)'.",
                isError: true
            )
        }

        let token = LCAgentKeychain.loadMCPToken(for: server.id)
        let reqID = allocateRequestID()

        do {
            let (responseBox, updatedSessionId) = try await Self.callRPCMethod(
                server: server,
                token: token,
                sessionId: sessionIdsByServer[server.id],
                requestID: reqID,
                method: "resources/read",
                params: ["uri": .string(uri)]
            )
            if let updatedSessionId {
                sessionIdsByServer[server.id] = updatedSessionId
            }

            let contents = responseBox.raw["contents"] as? [[String: Any]] ?? []
            if contents.isEmpty {
                return LCAgentToolExecutionOutcome(content: "MCP resource '\(uri)' returned empty contents.")
            }

            var outputParts: [String] = ["MCP Resource '\(uri)' (server: \(server.name)):"]
            var firstImageBase64: String? = nil

            for item in contents {
                let itemURI = (item["uri"] as? String) ?? uri
                let mime = (item["mimeType"] as? String) ?? ""
                if let text = item["text"] as? String {
                    outputParts.append("--- \(itemURI)\(mime.isEmpty ? "" : " (\(mime))") ---\n\(text)")
                } else if let blob = item["blob"] as? String {
                    if mime.lowercased().hasPrefix("image/"), firstImageBase64 == nil {
                        firstImageBase64 = blob
                        outputParts.append("[Image resource: \(itemURI) (\(mime))]")
                    } else if let rawData = Data(base64Encoded: blob), let utf8 = String(data: rawData, encoding: .utf8) {
                        outputParts.append("--- \(itemURI)\(mime.isEmpty ? "" : " (\(mime))") ---\n\(utf8)")
                    } else {
                        outputParts.append("[Binary blob resource: \(itemURI) (\(mime.isEmpty ? "application/octet-stream" : mime)), \(blob.count) base64 chars]")
                    }
                }
            }

            let combined = Self.truncateText(
                LCAgentKeychain.scrubSecrets(from: outputParts.joined(separator: "\n\n")),
                limit: Self.maxToolOutputChars
            )
            return LCAgentToolExecutionOutcome(
                content: combined,
                isError: false,
                imageBase64: firstImageBase64
            )
        } catch {
            return LCAgentToolExecutionOutcome(
                content: LCAgentKeychain.scrubSecrets(from: "mcp_read_resource failed for '\(uri)': \(error.localizedDescription)"),
                isError: true
            )
        }
    }

    // MARK: - Protocol Engine (Streamable HTTP 2025-06-18)

    private nonisolated static func performDiscovery(
        server: LCMCPServerConfig,
        token: String?
    ) async throws -> LCMCPDiscoveryResult {
        try await performStreamableHTTPDiscovery(server: server, token: token)
    }

    private nonisolated static func performStreamableHTTPDiscovery(
        server: LCMCPServerConfig,
        token: String?
    ) async throws -> LCMCPDiscoveryResult {
        let endpointURL = try validatedServerURL(server)
        try validateAuthTokenPresence(server: server, token: token)

        // 1. initialize
        let initParams: [String: Any] = [
            "protocolVersion": protocolVersion,
            "capabilities": [
                "roots": ["listChanged": false]
            ],
            "clientInfo": [
                "name": "LiveContainer",
                "version": "1.0"
            ]
        ]

        let (initResult, sessionId) = try await postStreamableRPC(
            url: endpointURL,
            server: server,
            token: token,
            sessionId: nil,
            requestID: 1,
            method: "initialize",
            params: initParams
        )

        let serverInfo = initResult["serverInfo"] as? [String: Any]
        let serverInfoName = serverInfo?["name"] as? String
        let serverInfoVersion = serverInfo?["version"] as? String
        let capabilities = initResult["capabilities"] as? [String: Any] ?? [:]
        let supportsResources = capabilities["resources"] != nil

        // 2. notifications/initialized (best-effort notification; HTTP 202/204/200 all valid)
        try? await postStreamableNotification(
            url: endpointURL,
            server: server,
            token: token,
            sessionId: sessionId,
            method: "notifications/initialized",
            params: nil
        )

        // 3. tools/list (with pagination)
        var rawTools: [[String: Any]] = []
        var cursor: String? = nil
        var reqId = 2
        for _ in 0..<maxPaginationPages {
            let params: [String: Any] = cursor.map { ["cursor": $0] } ?? [:]
            let (listResult, _) = try await postStreamableRPC(
                url: endpointURL,
                server: server,
                token: token,
                sessionId: sessionId,
                requestID: reqId,
                method: "tools/list",
                params: params
            )
            reqId += 1
            if let pageTools = listResult["tools"] as? [[String: Any]] {
                rawTools.append(contentsOf: pageTools)
            }
            if rawTools.count >= maxToolsPerServer {
                rawTools = Array(rawTools.prefix(maxToolsPerServer))
                break
            }
            if let next = listResult["nextCursor"] as? String, !next.isEmpty {
                cursor = next
            } else {
                break
            }
        }

        // 4. resources/list (only if advertised in capabilities)
        var rawResources: [[String: Any]] = []
        if supportsResources {
            var resCursor: String? = nil
            for _ in 0..<5 {
                let params: [String: Any] = resCursor.map { ["cursor": $0] } ?? [:]
                do {
                    let (resResult, _) = try await postStreamableRPC(
                        url: endpointURL,
                        server: server,
                        token: token,
                        sessionId: sessionId,
                        requestID: reqId,
                        method: "resources/list",
                        params: params
                    )
                    reqId += 1
                    if let pageResources = resResult["resources"] as? [[String: Any]] {
                        rawResources.append(contentsOf: pageResources)
                    }
                    if rawResources.count >= maxResourcesPerServer {
                        rawResources = Array(rawResources.prefix(maxResourcesPerServer))
                        break
                    }
                    if let next = resResult["nextCursor"] as? String, !next.isEmpty {
                        resCursor = next
                    } else {
                        break
                    }
                } catch LCMCPClientError.rpcError(let code, _) where code == -32601 {
                    break
                }
            }
        }

        let tools = buildToolSpecs(from: rawTools, server: server)
        let resources = buildResourceSpecs(from: rawResources, server: server)
        return LCMCPDiscoveryResult(
            sessionId: sessionId,
            tools: tools,
            resources: resources,
            serverInfoName: serverInfoName,
            serverInfoVersion: serverInfoVersion
        )
    }

    private nonisolated static func callRPCMethod(
        server: LCMCPServerConfig,
        token: String?,
        sessionId: String?,
        requestID: Int,
        method: String,
        params: [String: LCJSONValue]
    ) async throws -> (SendableJSONDict, String?) {
        let url = try validatedServerURL(server)
        try validateAuthTokenPresence(server: server, token: token)
        let foundationParams = params.mapValues { $0.toFoundationObject() }

        let (result, updatedSession) = try await postStreamableRPC(
            url: url,
            server: server,
            token: token,
            sessionId: sessionId,
            requestID: requestID,
            method: method,
            params: foundationParams
        )
        return (SendableJSONDict(raw: result), updatedSession)
    }

    // MARK: - Streamable HTTP Low-Level JSON-RPC + SSE Parser

    private enum MCPHTTPResponsePayload: @unchecked Sendable {
        case buffered(Data, HTTPURLResponse)
        case sseMessage(SendableJSONDict, HTTPURLResponse)
    }

    private final class MCPStreamableHTTPDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let maxResponseBytes: Int
        private let expectedRequestID: Int?
        private let customHeaderName: String?

        private var buffer = Data()
        private var totalBytesReceived: Int = 0
        private var httpResponse: HTTPURLResponse?
        private var isStreamingSSE = false
        private var sseLineBuffer = Data()
        private var sseCurrentEventName: String?
        private var sseCurrentDataLines: [String] = []
        private var fallbackSSEResponse: SendableJSONDict?
        private var customError: Error?
        private var isCancelled = false
        private var activeTask: URLSessionDataTask?
        private var continuation: CheckedContinuation<MCPHTTPResponsePayload, Error>?

        init(maxResponseBytes: Int, expectedRequestID: Int?, customHeaderName: String?) {
            self.maxResponseBytes = maxResponseBytes
            self.expectedRequestID = expectedRequestID
            self.customHeaderName = customHeaderName
            super.init()
        }

        func start(task: URLSessionDataTask, continuation cont: CheckedContinuation<MCPHTTPResponsePayload, Error>) {
            lock.lock()
            if isCancelled {
                lock.unlock()
                task.cancel()
                cont.resume(throwing: CancellationError())
                return
            }
            activeTask = task
            continuation = cont
            lock.unlock()
            task.resume()
        }

        func cancel() {
            lock.lock()
            isCancelled = true
            let task = activeTask
            lock.unlock()
            task?.cancel()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let targetURL = request.url else {
                lock.lock()
                if customError == nil {
                    customError = LCMCPClientError.invalidEndpoint("Redirect target URL is missing.")
                }
                lock.unlock()
                completionHandler(nil)
                return
            }
            do {
                _ = try LCAgentWebTools.validateSafeExternalURL(targetURL.absoluteString)
            } catch {
                lock.lock()
                if customError == nil {
                    customError = LCMCPClientError.invalidEndpoint(
                        LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
                    )
                }
                lock.unlock()
                completionHandler(nil)
                return
            }

            var sanitizedRequest = request
            if !Self.isSameOrigin(response.url, targetURL) {
                Self.stripSensitiveHeaders(from: &sanitizedRequest, customHeaderName: customHeaderName)
            }
            completionHandler(sanitizedRequest)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            lock.lock()
            if customError != nil {
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                customError = LCMCPClientError.invalidResponse("Non-HTTP response from MCP server.")
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            if http.expectedContentLength > Int64(maxResponseBytes) {
                customError = LCMCPClientError.invalidResponse(
                    "MCP response exceeded \(maxResponseBytes) byte limit."
                )
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            httpResponse = http
            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            isStreamingSSE = (expectedRequestID != nil)
                && (200...299).contains(http.statusCode)
                && contentType.contains("text/event-stream")
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            var earlyCompletion: (CheckedContinuation<MCPHTTPResponsePayload, Error>, MCPHTTPResponsePayload)? = nil
            var shouldCancel = false

            lock.lock()
            if continuation == nil || customError != nil {
                lock.unlock()
                return
            }

            let nextTotal = totalBytesReceived + data.count
            if nextTotal > maxResponseBytes {
                customError = LCMCPClientError.invalidResponse(
                    "MCP response exceeded \(maxResponseBytes) byte limit."
                )
                shouldCancel = true
            } else {
                totalBytesReceived = nextTotal
                if isStreamingSSE, let expectedID = expectedRequestID {
                    if let matched = consumeSSEChunkLocked(data, expectedID: expectedID),
                       let cont = continuation,
                       let http = httpResponse {
                        continuation = nil
                        earlyCompletion = (cont, .sseMessage(matched, http))
                        shouldCancel = true
                    }
                } else {
                    buffer.append(data)
                }
            }
            lock.unlock()

            if shouldCancel {
                dataTask.cancel()
            }
            if let (cont, payload) = earlyCompletion {
                cont.resume(returning: payload)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let cont = continuation
            continuation = nil
            let capturedError = customError
            let capturedResponse = httpResponse
            let capturedData = buffer
            let capturedIsSSE = isStreamingSSE
            let capturedExpectedID = expectedRequestID

            var flushedSSE: SendableJSONDict? = nil
            if cont != nil, capturedError == nil, error == nil, capturedIsSSE, let expectedID = capturedExpectedID {
                flushedSSE = flushSSELocked(expectedID: expectedID) ?? fallbackSSEResponse
            }
            lock.unlock()

            guard let cont else { return }

            if let capturedError {
                cont.resume(throwing: capturedError)
                return
            }
            if let error {
                cont.resume(throwing: error)
                return
            }
            guard let capturedResponse else {
                cont.resume(throwing: LCMCPClientError.invalidResponse("No HTTP response received from MCP server."))
                return
            }
            if capturedIsSSE {
                if let flushedSSE {
                    cont.resume(returning: .sseMessage(flushedSSE, capturedResponse))
                } else {
                    cont.resume(throwing: LCMCPClientError.invalidResponse("SSE stream ended without a matching JSON-RPC response."))
                }
                return
            }
            cont.resume(returning: .buffered(capturedData, capturedResponse))
        }

        private func consumeSSEChunkLocked(_ data: Data, expectedID: Int) -> SendableJSONDict? {
            sseLineBuffer.append(data)
            var cursor = sseLineBuffer.startIndex
            let end = sseLineBuffer.endIndex
            while cursor < end, let newlineIdx = sseLineBuffer[cursor..<end].firstIndex(of: 0x0A) {
                var lineBytes = sseLineBuffer[cursor..<newlineIdx]
                cursor = sseLineBuffer.index(after: newlineIdx)
                if lineBytes.last == 0x0D {
                    lineBytes = lineBytes.dropLast()
                }
                let line = String(decoding: lineBytes, as: UTF8.self)
                if let matched = processSSELineLocked(line, expectedID: expectedID) {
                    sseLineBuffer.removeAll(keepingCapacity: false)
                    return matched
                }
            }
            if cursor > sseLineBuffer.startIndex {
                sseLineBuffer.removeSubrange(sseLineBuffer.startIndex..<cursor)
            }
            return nil
        }

        private func flushSSELocked(expectedID: Int) -> SendableJSONDict? {
            if !sseLineBuffer.isEmpty {
                var lineBytes = sseLineBuffer[...]
                sseLineBuffer.removeAll(keepingCapacity: false)
                if lineBytes.last == 0x0D {
                    lineBytes = lineBytes.dropLast()
                }
                let line = String(decoding: lineBytes, as: UTF8.self)
                if let matched = processSSELineLocked(line, expectedID: expectedID) {
                    return matched
                }
            }
            return dispatchPendingSSEEventLocked(expectedID: expectedID)
        }

        private func processSSELineLocked(_ line: String, expectedID: Int) -> SendableJSONDict? {
            if line.isEmpty {
                return dispatchPendingSSEEventLocked(expectedID: expectedID)
            }
            if line.hasPrefix(":") {
                return nil
            }
            if line.hasPrefix("event:") {
                var value = String(line.dropFirst(6))
                if value.hasPrefix(" ") {
                    value.removeFirst()
                }
                sseCurrentEventName = value.trimmingCharacters(in: .whitespaces)
                return nil
            }
            if line.hasPrefix("data:") {
                var value = String(line.dropFirst(5))
                if value.hasPrefix(" ") {
                    value.removeFirst()
                }
                sseCurrentDataLines.append(value)
                return nil
            }
            return nil
        }

        private func dispatchPendingSSEEventLocked(expectedID: Int) -> SendableJSONDict? {
            guard !sseCurrentDataLines.isEmpty else {
                sseCurrentEventName = nil
                return nil
            }
            let eventName = sseCurrentEventName
            let payloadText = sseCurrentDataLines.joined(separator: "\n")
            sseCurrentDataLines.removeAll(keepingCapacity: true)
            sseCurrentEventName = nil

            if let eventName, !eventName.isEmpty, eventName != "message" {
                return nil
            }

            let trimmed = payloadText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "[DONE]",
                  let payloadData = trimmed.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: payloadData, options: []) else {
                return nil
            }

            let candidates: [[String: Any]]
            if let obj = parsed as? [String: Any] {
                candidates = [obj]
            } else if let arr = parsed as? [[String: Any]] {
                candidates = arr
            } else {
                return nil
            }

            for candidate in candidates {
                if LCMCPClientManager.jsonRPCIDMatches(candidate["id"], expected: expectedID) {
                    return SendableJSONDict(raw: candidate)
                }
                if candidate["result"] != nil || candidate["error"] != nil {
                    fallbackSSEResponse = SendableJSONDict(raw: candidate)
                }
            }
            return nil
        }

        private static func isSameOrigin(_ lhs: URL?, _ rhs: URL?) -> Bool {
            guard let lhs, let rhs,
                  let lhsScheme = lhs.scheme?.lowercased(),
                  let rhsScheme = rhs.scheme?.lowercased(),
                  let lhsHost = lhs.host?.lowercased(),
                  let rhsHost = rhs.host?.lowercased() else {
                return false
            }
            guard lhsScheme == rhsScheme, lhsHost == rhsHost else { return false }
            let lhsPort = lhs.port ?? (lhsScheme == "https" ? 443 : (lhsScheme == "http" ? 80 : nil))
            let rhsPort = rhs.port ?? (rhsScheme == "https" ? 443 : (rhsScheme == "http" ? 80 : nil))
            return lhsPort == rhsPort
        }

        private static func stripSensitiveHeaders(from request: inout URLRequest, customHeaderName: String?) {
            var lowerNames: Set<String> = ["authorization", "cookie"]
            let trimmedCustom = customHeaderName?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmedCustom, !trimmedCustom.isEmpty {
                lowerNames.insert(trimmedCustom.lowercased())
            }
            if let existing = request.allHTTPHeaderFields {
                for key in existing.keys where lowerNames.contains(key.lowercased()) {
                    request.setValue(nil, forHTTPHeaderField: key)
                }
            }
            request.setValue(nil, forHTTPHeaderField: "Authorization")
            request.setValue(nil, forHTTPHeaderField: "Cookie")
            if let trimmedCustom, !trimmedCustom.isEmpty {
                request.setValue(nil, forHTTPHeaderField: trimmedCustom)
            }
        }
    }

    private nonisolated static func performStreamableHTTPRequest(
        request: URLRequest,
        timeout: TimeInterval,
        maxResponseBytes: Int,
        expectedRequestID: Int?,
        customHeaderName: String?
    ) async throws -> MCPHTTPResponsePayload {
        let delegate = MCPStreamableHTTPDelegate(
            maxResponseBytes: maxResponseBytes,
            expectedRequestID: expectedRequestID,
            customHeaderName: customHeaderName
        )
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(timeout, 60)
        config.httpCookieStorage = nil
        config.urlCache = nil

        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                delegate.start(task: task, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    private nonisolated static func effectiveCustomHeaderName(for server: LCMCPServerConfig) -> String? {
        if server.authMode == .customHeader {
            return LCAgentKeychain.sanitizeHeaderName(server.customHeaderName, fallback: "X-API-Key")
        }
        let cleaned = server.customHeaderName.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private nonisolated static func postStreamableRPC(
        url: URL,
        server: LCMCPServerConfig,
        token: String?,
        sessionId: String?,
        requestID: Int,
        method: String,
        params: [String: Any]?
    ) async throws -> ([String: Any], String?) {
        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestID,
            "method": method
        ]
        if let params {
            payload["params"] = params
        }
        let bodyData = try JSONSerialization.data(withJSONObject: payload, options: [])

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpBody = bodyData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let sessionId, !sessionId.isEmpty {
            request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id")
        }
        applyAuthHeaders(to: &request, server: server, token: token)

        let payloadResult = try await performStreamableHTTPRequest(
            request: request,
            timeout: 45,
            maxResponseBytes: maxResponseBytes,
            expectedRequestID: requestID,
            customHeaderName: effectiveCustomHeaderName(for: server)
        )

        let http: HTTPURLResponse
        let rpcMessage: [String: Any]

        switch payloadResult {
        case .sseMessage(let msgBox, let response):
            http = response
            rpcMessage = msgBox.raw
        case .buffered(let data, let response):
            http = response

            if http.statusCode == 404 && sessionId != nil {
                throw LCMCPClientError.sessionExpired
            }

            guard (200...299).contains(http.statusCode) else {
                let preview = String(data: data.prefix(400), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if http.statusCode == 405 {
                    throw LCMCPClientError.httpError(
                        405,
                        "Method Not Allowed on POST. Verify the server implements MCP Streamable HTTP (2025-06-18) on this endpoint."
                    )
                }
                throw LCMCPClientError.httpError(http.statusCode, scrubErrorMessage(preview, token: token))
            }

            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            if contentType.contains("text/event-stream") {
                rpcMessage = try parseSSEJSONRPCMessage(data: data, expectedID: requestID)
            } else {
                rpcMessage = try parseJSONRPCBody(data: data, expectedID: requestID)
            }
        }

        let returnedSessionId = extractSessionId(from: http) ?? sessionId
        let resultObj = try extractJSONRPCResult(from: rpcMessage)
        return (resultObj, returnedSessionId)
    }

    private nonisolated static func postStreamableNotification(
        url: URL,
        server: LCMCPServerConfig,
        token: String?,
        sessionId: String?,
        method: String,
        params: [String: Any]?
    ) async throws {
        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method
        ]
        if let params {
            payload["params"] = params
        }
        let bodyData = try JSONSerialization.data(withJSONObject: payload, options: [])

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpBody = bodyData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let sessionId, !sessionId.isEmpty {
            request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id")
        }
        applyAuthHeaders(to: &request, server: server, token: token)

        _ = try await performStreamableHTTPRequest(
            request: request,
            timeout: 20,
            maxResponseBytes: maxControlResponseBytes,
            expectedRequestID: nil,
            customHeaderName: effectiveCustomHeaderName(for: server)
        )
    }

    private nonisolated static func sendBestEffortSessionDelete(
        server: LCMCPServerConfig,
        sessionId: String,
        token: String?
    ) async {
        guard let url = try? validatedServerURL(server) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 10
        request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        applyAuthHeaders(to: &request, server: server, token: token)

        _ = try? await performStreamableHTTPRequest(
            request: request,
            timeout: 10,
            maxResponseBytes: maxControlResponseBytes,
            expectedRequestID: nil,
            customHeaderName: effectiveCustomHeaderName(for: server)
        )
    }

    private nonisolated static func parseJSONRPCBody(data: Data, expectedID: Int) throws -> [String: Any] {
        guard !data.isEmpty else {
            throw LCMCPClientError.invalidResponse("Empty JSON-RPC response body.")
        }
        // Some servers return SSE even without setting text/event-stream header.
        if let text = String(data: data, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("event:") || trimmed.hasPrefix("data:") {
                return try parseSSEJSONRPCMessage(data: data, expectedID: expectedID)
            }
        }

        let parsed = try JSONSerialization.jsonObject(with: data, options: [])
        if let dict = parsed as? [String: Any] {
            return dict
        }
        if let batch = parsed as? [[String: Any]] {
            if let matched = batch.first(where: { jsonRPCIDMatches($0["id"], expected: expectedID) }) {
                return matched
            }
            if let firstResponse = batch.first(where: { $0["result"] != nil || $0["error"] != nil }) {
                return firstResponse
            }
        }
        throw LCMCPClientError.invalidResponse("Expected JSON-RPC object or batch array.")
    }

    private nonisolated static func parseSSEJSONRPCMessage(data: Data, expectedID: Int) throws -> [String: Any] {
        guard let rawText = String(data: data, encoding: .utf8) else {
            throw LCMCPClientError.invalidResponse("Could not decode SSE stream as UTF-8.")
        }

        let normalized = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var events: [String] = []
        var currentDataLines: [String] = []

        for line in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let strLine = String(line)
            if strLine.isEmpty {
                if !currentDataLines.isEmpty {
                    events.append(currentDataLines.joined(separator: "\n"))
                    currentDataLines.removeAll(keepingCapacity: true)
                }
                continue
            }
            if strLine.hasPrefix(":") {
                continue
            }
            if strLine.hasPrefix("data:") {
                var value = String(strLine.dropFirst(5))
                if value.hasPrefix(" ") {
                    value.removeFirst()
                }
                currentDataLines.append(value)
            }
        }
        if !currentDataLines.isEmpty {
            events.append(currentDataLines.joined(separator: "\n"))
        }

        var fallbackResponse: [String: Any]? = nil
        for payloadText in events {
            let trimmed = payloadText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "[DONE]",
                  let payloadData = trimmed.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: payloadData, options: []) else {
                continue
            }
            let candidates: [[String: Any]]
            if let obj = parsed as? [String: Any] {
                candidates = [obj]
            } else if let arr = parsed as? [[String: Any]] {
                candidates = arr
            } else {
                continue
            }

            for candidate in candidates {
                if jsonRPCIDMatches(candidate["id"], expected: expectedID) {
                    return candidate
                }
                if candidate["result"] != nil || candidate["error"] != nil {
                    fallbackResponse = candidate
                }
            }
        }

        if let fallbackResponse {
            return fallbackResponse
        }
        throw LCMCPClientError.invalidResponse("SSE stream ended without a matching JSON-RPC response.")
    }

    private nonisolated static func extractJSONRPCResult(from message: [String: Any]) throws -> [String: Any] {
        if let errObj = message["error"] as? [String: Any] {
            let code = (errObj["code"] as? Int) ?? -32000
            let msg = (errObj["message"] as? String) ?? "Unknown JSON-RPC error"
            throw LCMCPClientError.rpcError(code, LCAgentKeychain.scrubSecrets(from: msg))
        }
        if let resultDict = message["result"] as? [String: Any] {
            return resultDict
        }
        if message["result"] != nil {
            return ["value": message["result"] as Any]
        }
        throw LCMCPClientError.invalidResponse("JSON-RPC response missing 'result' and 'error'.")
    }

    private nonisolated static func jsonRPCIDMatches(_ rawID: Any?, expected: Int) -> Bool {
        if let intID = rawID as? Int {
            return intID == expected
        }
        if let numID = rawID as? NSNumber {
            return numID.intValue == expected
        }
        if let strID = rawID as? String {
            return Int(strID) == expected
        }
        return false
    }

    private nonisolated static func extractSessionId(from response: HTTPURLResponse) -> String? {
        for (key, value) in response.allHeaderFields {
            if let keyStr = key as? String,
               keyStr.lowercased() == "mcp-session-id",
               let valStr = value as? String {
                let trimmed = valStr.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    // MARK: - Tool & Schema Sanitization

    private nonisolated static func buildToolSpecs(
        from rawTools: [[String: Any]],
        server: LCMCPServerConfig
    ) -> [LCMCPToolSpec] {
        var specs: [LCMCPToolSpec] = []
        var usedNames: Set<String> = []

        for raw in rawTools {
            guard let originalName = (raw["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !originalName.isEmpty else {
                continue
            }
            let description = (raw["description"] as? String) ?? ""
            let rawSchema = raw["inputSchema"] as? [String: Any] ?? [:]
            let normalizedSchema = normalizeToolInputSchema(rawSchema)
            var exposedName = sanitizeExposedToolName(
                serverId: server.id,
                serverSlug: server.slug,
                originalName: originalName
            )
            if usedNames.contains(exposedName) {
                var suffix = 2
                while usedNames.contains(exposedName) {
                    let tag = "_\(suffix)"
                    let base = String(exposedName.prefix(max(1, 64 - tag.count)))
                    exposedName = base + tag
                    suffix += 1
                }
            }
            usedNames.insert(exposedName)

            specs.append(
                LCMCPToolSpec(
                    serverId: server.id,
                    serverName: server.name,
                    exposedName: exposedName,
                    originalName: originalName,
                    description: description,
                    inputSchema: normalizedSchema
                )
            )
        }
        return specs
    }

    private nonisolated static func buildResourceSpecs(
        from rawResources: [[String: Any]],
        server: LCMCPServerConfig
    ) -> [LCMCPResourceSpec] {
        rawResources.compactMap { raw in
            guard let uri = (raw["uri"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !uri.isEmpty else {
                return nil
            }
            let name = (raw["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let description = (raw["description"] as? String) ?? ""
            let mimeType = raw["mimeType"] as? String
            return LCMCPResourceSpec(
                serverId: server.id,
                uri: uri,
                name: (name?.isEmpty == false) ? name! : uri,
                description: description,
                mimeType: mimeType
            )
        }
    }

    /// Sanitizes an MCP tool name to strictly match `^[a-zA-Z0-9_-]{1,64}$`
    /// (`mcp__<slug>__<name>`, truncating with a stable 8-hex SHA-256 suffix when >64 chars).
    nonisolated static func sanitizeExposedToolName(
        serverId: String,
        serverSlug: String,
        originalName: String
    ) -> String {
        let cleanSlug = sanitizeIdentifierSegment(serverSlug, fallback: "server")
        let cleanTool = sanitizeIdentifierSegment(originalName, fallback: "tool")
        let candidate = "mcp__\(cleanSlug)__\(cleanTool)"
        if candidate.count <= 64 {
            return candidate
        }
        let hashInput = Data("\(serverId):\(originalName)".utf8)
        let digest = SHA256.hash(data: hashInput)
        let shortHash = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        let maxPrefix = 64 - 1 - shortHash.count // 55 chars
        var prefix = String(candidate.prefix(maxPrefix))
        while prefix.hasSuffix("_") || prefix.hasSuffix("-") {
            prefix.removeLast()
        }
        if prefix.isEmpty {
            prefix = "mcp"
        }
        return "\(prefix)_\(shortHash)"
    }

    private nonisolated static func sanitizeIdentifierSegment(_ raw: String, fallback: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        var lastWasSeparator = false
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            let isValid = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x5F // _
                || v == 0x2D // -
            if isValid {
                out.unicodeScalars.append(scalar)
                lastWasSeparator = (v == 0x5F || v == 0x2D)
            } else if !lastWasSeparator && !out.isEmpty {
                out.append("_")
                lastWasSeparator = true
            }
        }
        while out.hasPrefix("_") || out.hasPrefix("-") {
            out.removeFirst()
        }
        while out.hasSuffix("_") || out.hasSuffix("-") {
            out.removeLast()
        }
        return out.isEmpty ? fallback : out
    }

    /// Guarantees top-level `"type": "object"` + `"properties": {}` and sanitizes nested
    /// schemas so Anthropic, OpenAI, Gemini, and AWS Bedrock Converse all accept it cleanly.
    nonisolated static func normalizeToolInputSchema(_ raw: [String: Any]) -> [String: LCJSONValue] {
        var dict: [String: LCJSONValue] = [:]
        for (key, value) in raw {
            // Strip JSON Schema meta keys that strict providers (e.g. Gemini / Bedrock) reject.
            if key == "$schema" || key == "$id" || key == "$defs" || key == "definitions" {
                continue
            }
            dict[key] = normalizeSchemaValue(LCJSONValue.fromFoundationObject(value))
        }

        dict["type"] = .string("object")
        if case .object(let props) = dict["properties"] {
            dict["properties"] = .object(props)
        } else {
            dict["properties"] = .object([:])
        }

        // Remove top-level combinators that Anthropic/OpenAI/Gemini reject at tool root.
        dict.removeValue(forKey: "oneOf")
        dict.removeValue(forKey: "anyOf")
        dict.removeValue(forKey: "allOf")
        dict.removeValue(forKey: "not")

        // Ensure required only references defined property keys.
        if case .array(let reqItems) = dict["required"],
           case .object(let props) = dict["properties"] {
            let filtered = reqItems.compactMap { item -> LCJSONValue? in
                guard case .string(let key) = item, props[key] != nil else { return nil }
                return .string(key)
            }
            if filtered.isEmpty {
                dict.removeValue(forKey: "required")
            } else {
                dict["required"] = .array(filtered)
            }
        }

        return dict
    }

    private nonisolated static func normalizeSchemaValue(_ value: LCJSONValue, depth: Int = 0) -> LCJSONValue {
        guard depth < 32 else { return value }
        switch value {
        case .object(var obj):
            obj.removeValue(forKey: "$schema")
            obj.removeValue(forKey: "$id")
            for (k, v) in obj {
                obj[k] = normalizeSchemaValue(v, depth: depth + 1)
            }
            if obj["type"] == .string("object"), obj["properties"] == nil {
                obj["properties"] = .object([:])
            }
            if obj["type"] == .string("array"), obj["items"] == nil {
                obj["items"] = .object(["type": .string("string")])
            }
            return .object(obj)
        case .array(let items):
            return .array(items.map { normalizeSchemaValue($0, depth: depth + 1) })
        default:
            return value
        }
    }

    // MARK: - Result Parsing

    private nonisolated static func parseToolCallResult(
        _ result: [String: Any],
        toolName: String,
        serverName: String
    ) -> LCAgentToolExecutionOutcome {
        let isError = (result["isError"] as? Bool) == true
        let contentBlocks = result["content"] as? [[String: Any]] ?? []

        var textParts: [String] = []
        var firstImageBase64: String? = nil

        for block in contentBlocks {
            let type = (block["type"] as? String)?.lowercased() ?? "text"
            switch type {
            case "text":
                if let text = block["text"] as? String, !text.isEmpty {
                    textParts.append(text)
                }
            case "image":
                let mime = (block["mimeType"] as? String) ?? "image/png"
                if let b64 = block["data"] as? String, !b64.isEmpty {
                    if firstImageBase64 == nil {
                        firstImageBase64 = b64
                    }
                    textParts.append("[Image returned by \(toolName) (\(mime), \(b64.count) base64 chars)]")
                }
            case "audio":
                let mime = (block["mimeType"] as? String) ?? "audio/mpeg"
                textParts.append("[Audio returned by \(toolName) (\(mime))]")
            case "resource":
                if let res = block["resource"] as? [String: Any] {
                    let uri = (res["uri"] as? String) ?? "(resource)"
                    if let text = res["text"] as? String {
                        textParts.append("Resource \(uri):\n\(text)")
                    } else if let blob = res["blob"] as? String {
                        let mime = (res["mimeType"] as? String) ?? "application/octet-stream"
                        if mime.lowercased().hasPrefix("image/"), firstImageBase64 == nil {
                            firstImageBase64 = blob
                        }
                        textParts.append("[Embedded resource \(uri) (\(mime))]")
                    }
                }
            case "resource_link":
                let uri = (block["uri"] as? String) ?? ""
                let name = (block["name"] as? String) ?? uri
                textParts.append("Resource link: \(name) (\(uri))")
            default:
                if let text = block["text"] as? String, !text.isEmpty {
                    textParts.append(text)
                }
            }
        }

        if textParts.isEmpty, let structured = result["structuredContent"] {
            if let data = try? JSONSerialization.data(withJSONObject: structured, options: [.prettyPrinted, .sortedKeys]),
               let jsonText = String(data: data, encoding: .utf8) {
                textParts.append(jsonText)
            }
        }

        let rawOutput = textParts.isEmpty
            ? "MCP tool '\(toolName)' on '\(serverName)' completed with no output."
            : textParts.joined(separator: "\n\n")
        let scrubbed = LCAgentKeychain.scrubSecrets(from: rawOutput)
        let clipped = truncateText(scrubbed, limit: maxToolOutputChars)

        return LCAgentToolExecutionOutcome(
            content: clipped,
            isError: isError,
            imageBase64: firstImageBase64
        )
    }

    // MARK: - Networking, Validation & Persistence Helpers

    private nonisolated static func validatedServerURL(_ server: LCMCPServerConfig) throws -> URL {
        do {
            return try LCAgentWebTools.validateSafeExternalURL(server.url)
        } catch {
            throw LCMCPClientError.invalidEndpoint(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    private nonisolated static func validateAuthTokenPresence(server: LCMCPServerConfig, token: String?) throws {
        guard server.authMode.requiresToken else { return }
        let cleaned = LCAgentKeychain.sanitizeSecret(token ?? "")
        guard !cleaned.isEmpty else {
            throw LCMCPClientError.missingAuthToken(server.name)
        }
    }

    private nonisolated static func applyAuthHeaders(
        to request: inout URLRequest,
        server: LCMCPServerConfig,
        token: String?
    ) {
        let cleaned = LCAgentKeychain.sanitizeSecret(token ?? "")
        guard !cleaned.isEmpty else { return }
        switch server.authMode {
        case .none:
            break
        case .bearer:
            request.setValue("Bearer \(cleaned)", forHTTPHeaderField: "Authorization")
        case .customHeader:
            let headerName = LCAgentKeychain.sanitizeHeaderName(server.customHeaderName, fallback: "X-API-Key")
            request.setValue(cleaned, forHTTPHeaderField: headerName)
        }
    }

    private nonisolated static func scrubErrorMessage(_ raw: String, token: String?) -> String {
        var scrubbed = LCAgentKeychain.scrubSecrets(from: raw)
        if let token {
            let cleaned = LCAgentKeychain.sanitizeSecret(token)
            if !cleaned.isEmpty {
                scrubbed = scrubbed.replacingOccurrences(of: cleaned, with: "[REDACTED]")
            }
        }
        return scrubbed
    }

    private nonisolated static func truncateText(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n… [truncated to \(limit) chars of \(text.count) chars]"
    }

    private func allocateRequestID() -> Int {
        defer { nextRequestID += 1 }
        return nextRequestID
    }

    private func findToolSpec(exposedName: String) -> (LCMCPServerConfig, LCMCPToolSpec)? {
        for server in servers where server.isEnabled {
            if let spec = discoveredToolsByServer[server.id]?.first(where: { $0.exposedName == exposedName }) {
                return (server, spec)
            }
        }
        return nil
    }

    private func uniqueSlug(for candidate: String, excludingId: String) -> String {
        let base = LCMCPServerConfig.makeSlug(from: candidate)
        let taken = Set(servers.filter { $0.id != excludingId }.map(\.slug))
        if !taken.contains(base) {
            return base
        }
        var suffix = 2
        while true {
            let next = "\(base)_\(suffix)"
            if !taken.contains(next) {
                return next
            }
            suffix += 1
        }
    }

    private func saveServersToDisk() {
        let url = Self.serversFileURL
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(servers)
            try data.write(to: url, options: .atomic)
        } catch {
            // Non-fatal persistence failure; state remains in memory.
        }
    }

    private func saveWebSearchConfigToDisk(_ config: LCWebSearchConfig) {
        let url = Self.webSearchConfigFileURL
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(config)
            try data.write(to: url, options: .atomic)
        } catch {
            // Non-fatal persistence failure; state remains in memory.
        }
    }

    private nonisolated static func loadServersFromDisk() -> [LCMCPServerConfig] {
        guard let data = try? Data(contentsOf: serversFileURL),
              let decoded = try? JSONDecoder().decode([LCMCPServerConfig].self, from: data) else {
            return []
        }
        return decoded
    }

    nonisolated static func loadWebSearchConfigFromDisk() -> LCWebSearchConfig {
        guard let data = try? Data(contentsOf: webSearchConfigFileURL),
              let decoded = try? JSONDecoder().decode(LCWebSearchConfig.self, from: data) else {
            return LCWebSearchConfig()
        }
        return decoded
    }
}
