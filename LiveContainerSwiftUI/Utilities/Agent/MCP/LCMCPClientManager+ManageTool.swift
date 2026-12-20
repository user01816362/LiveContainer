//
//  LCMCPClientManager+ManageTool.swift
//  LiveContainerSwiftUI
//
//  Built-in mcp_manage tool action handlers and server status formatting helpers.
//

import Foundation

extension LCMCPClientManager {
    func executeMCPManage(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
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
}
