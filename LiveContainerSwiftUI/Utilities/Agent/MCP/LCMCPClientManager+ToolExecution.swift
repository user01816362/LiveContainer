//
//  LCMCPClientManager+ToolExecution.swift
//  LiveContainerSwiftUI
//
//  MCP tool definition synthesis, system prompt summary, and tool/resource execution.
//

import Foundation

extension LCMCPClientManager {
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
}
