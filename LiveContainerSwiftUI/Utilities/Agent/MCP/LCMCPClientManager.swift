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
struct SendableJSONDict: @unchecked Sendable {
    let raw: [String: Any]
}

// MARK: - MCP Client Manager

@MainActor
@Observable
final class LCMCPClientManager {
    static let shared = LCMCPClientManager()

    nonisolated static let protocolVersion = "2025-06-18"
    nonisolated static let maxToolOutputChars = 40_000

    private(set) var servers: [LCMCPServerConfig] = []
    var webSearchConfig: LCWebSearchConfig = LCWebSearchConfig()
    private(set) var connectionStates: [String: LCMCPConnectionState] = [:]
    private(set) var discoveredToolsByServer: [String: [LCMCPToolSpec]] = [:]
    private(set) var discoveredResourcesByServer: [String: [LCMCPResourceSpec]] = [:]

    @ObservationIgnored
    var sessionIdsByServer: [String: String] = [:]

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


    // MARK: - Instance & Persistence Helpers

    func allocateRequestID() -> Int {
        defer { nextRequestID += 1 }
        return nextRequestID
    }

    func findToolSpec(exposedName: String) -> (LCMCPServerConfig, LCMCPToolSpec)? {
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
