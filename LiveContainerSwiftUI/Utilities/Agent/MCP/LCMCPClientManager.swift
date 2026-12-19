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
        }
    }
}

// MARK: - MCP Discovery Result

struct LCMCPDiscoveryResult: Sendable {
    let sessionId: String?
    let tools: [LCMCPToolSpec]
    let resources: [LCMCPResourceSpec]
    let serverInfoName: String?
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

    private(set) var servers: [LCMCPServerConfig] = []
    var webSearchConfig: LCWebSearchConfig = LCWebSearchConfig()
    private(set) var connectionStates: [String: LCMCPConnectionState] = [:]
    private(set) var discoveredToolsByServer: [String: [LCMCPToolSpec]] = [:]
    private(set) var discoveredResourcesByServer: [String: [LCMCPResourceSpec]] = [:]

    @ObservationIgnored
    private var sessionIdsByServer: [String: String] = [:]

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
        name.hasPrefix("mcp__") || name == "mcp_list_resources" || name == "mcp_read_resource"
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
        guard let server = servers.first(where: { $0.id == serverId }) else { return }
        guard server.isEnabled else {
            connectionStates[serverId] = .disconnected
            return
        }

        connectionStates[serverId] = .connecting
        let token = LCAgentKeychain.loadMCPToken(for: server.id)

        do {
            let discovery = try await Self.performDiscovery(server: server, token: token)
            // Verify server still exists and remains enabled after async network call.
            guard servers.contains(where: { $0.id == serverId && $0.isEnabled }) else {
                connectionStates[serverId] = .disconnected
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
            let scrubbed = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
            discoveredToolsByServer.removeValue(forKey: serverId)
            discoveredResourcesByServer.removeValue(forKey: serverId)
            sessionIdsByServer.removeValue(forKey: serverId)
            connectionStates[serverId] = .error(scrubbed)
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
                group.addTask { @MainActor in
                    await self.connectAndDiscover(serverId: serverId)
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
            return .failure(error)
        }
    }

    // MARK: - Tool Definitions & System Prompt Summary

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
        let connectedServers = servers
            .filter { $0.isEnabled && (connectionStates[$0.id]?.isConnected == true) }
            .sorted { $0.slug < $1.slug }
        guard !connectedServers.isEmpty else { return nil }

        var lines: [String] = ["Connected MCP Servers (\(connectedServers.count)):"]
        var totalResources = 0
        for server in connectedServers {
            let tools = discoveredToolsByServer[server.id] ?? []
            let resources = discoveredResourcesByServer[server.id] ?? []
            totalResources += resources.count
            let toolNames = tools.prefix(12).map(\.exposedName).joined(separator: ", ")
            let suffix = tools.count > 12 ? " (+\(tools.count - 12) more)" : ""
            var line = "- \(server.name) (slug=\(server.slug), \(server.transport.shortLabel)): \(tools.count) tool(s)"
            if !resources.isEmpty {
                line += ", \(resources.count) resource(s)"
            }
            if !toolNames.isEmpty {
                line += " — \(toolNames)\(suffix)"
            }
            lines.append(line)
        }
        if totalResources > 0 {
            lines.append("Use `mcp_list_resources` and `mcp_read_resource` to browse and read exposed MCP resources.")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Tool Execution

    func executeToolCall(_ call: LCAgentToolCall) async -> LCAgentToolExecutionOutcome {
        let args = call.decodedArguments() ?? [:]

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
            serverInfoName: serverInfoName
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

        let session = makeEphemeralSession(timeout: 45)
        defer { session.finishTasksAndInvalidate() }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LCMCPClientError.invalidResponse("Non-HTTP response from MCP server.")
        }

        if data.count > maxResponseBytes {
            throw LCMCPClientError.invalidResponse("MCP response exceeded 4 MB limit.")
        }

        let returnedSessionId = extractSessionId(from: http) ?? sessionId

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
            throw LCMCPClientError.httpError(http.statusCode, LCAgentKeychain.scrubSecrets(from: preview))
        }

        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        let rpcMessage: [String: Any]
        if contentType.contains("text/event-stream") {
            rpcMessage = try parseSSEJSONRPCMessage(data: data, expectedID: requestID)
        } else {
            rpcMessage = try parseJSONRPCBody(data: data, expectedID: requestID)
        }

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

        let session = makeEphemeralSession(timeout: 20)
        defer { session.finishTasksAndInvalidate() }
        _ = try await session.data(for: request)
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

        let session = makeEphemeralSession(timeout: 10)
        defer { session.finishTasksAndInvalidate() }
        _ = try? await session.data(for: request)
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

    private nonisolated static func normalizeSchemaValue(_ value: LCJSONValue) -> LCJSONValue {
        switch value {
        case .object(var obj):
            obj.removeValue(forKey: "$schema")
            obj.removeValue(forKey: "$id")
            for (k, v) in obj {
                obj[k] = normalizeSchemaValue(v)
            }
            if obj["type"] == .string("object"), obj["properties"] == nil {
                obj["properties"] = .object([:])
            }
            if obj["type"] == .string("array"), obj["items"] == nil {
                obj["items"] = .object(["type": .string("string")])
            }
            return .object(obj)
        case .array(let items):
            return .array(items.map(normalizeSchemaValue))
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

    private nonisolated static func makeEphemeralSession(timeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(timeout, 60)
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config)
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
