//
//  LCMCPModels.swift
//  LiveContainerSwiftUI
//
//  Sendable, Codable models for Model Context Protocol (MCP) Streamable HTTP
//  (2025-06-18) servers, discovered tools & resources, connection
//  state, and live Web Search provider configuration.
//

import Foundation

// MARK: - MCP Transport & Authentication

enum LCMCPTransportKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case streamableHTTP = "streamable_http"

    var id: String { rawValue }

    var displayName: String {
        "Streamable HTTP (MCP 2025-06-18)"
    }

    var shortLabel: String {
        "Streamable HTTP"
    }

    init(from decoder: Decoder) throws {
        _ = try? decoder.singleValueContainer().decode(String.self)
        self = .streamableHTTP
    }
}

enum LCMCPAuthMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case none = "none"
    case bearer = "bearer"
    case customHeader = "custom_header"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none:
            return "None"
        case .bearer:
            return "Bearer Token"
        case .customHeader:
            return "Custom Header"
        }
    }

    var requiresToken: Bool {
        switch self {
        case .none:
            return false
        case .bearer, .customHeader:
            return true
        }
    }
}

// MARK: - MCP Server Configuration

struct LCMCPServerConfig: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: String
    var name: String
    var slug: String
    var url: String
    var transport: LCMCPTransportKind
    var authMode: LCMCPAuthMode
    var customHeaderName: String
    var isEnabled: Bool
    let createdAt: Date

    init(
        id: String = UUID().uuidString,
        name: String,
        slug: String? = nil,
        url: String,
        transport: LCMCPTransportKind = .streamableHTTP,
        authMode: LCMCPAuthMode = .none,
        customHeaderName: String = "X-API-Key",
        isEnabled: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        let resolvedSlug = (slug ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.slug = resolvedSlug.isEmpty ? Self.makeSlug(from: name) : Self.makeSlug(from: resolvedSlug)
        self.url = url
        self.transport = transport
        self.authMode = authMode
        self.customHeaderName = customHeaderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "X-API-Key"
            : customHeaderName
        self.isEnabled = isEnabled
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case slug
        case url
        case transport
        case authMode
        case customHeaderName
        case isEnabled
        case createdAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        let decodedName = try container.decode(String.self, forKey: .name)
        self.name = decodedName
        let decodedSlug = try container.decodeIfPresent(String.self, forKey: .slug) ?? ""
        self.slug = decodedSlug.isEmpty ? Self.makeSlug(from: decodedName) : Self.makeSlug(from: decodedSlug)
        self.url = try container.decode(String.self, forKey: .url)
        self.transport = try container.decodeIfPresent(LCMCPTransportKind.self, forKey: .transport) ?? .streamableHTTP
        self.authMode = try container.decodeIfPresent(LCMCPAuthMode.self, forKey: .authMode) ?? .none
        let header = try container.decodeIfPresent(String.self, forKey: .customHeaderName) ?? "X-API-Key"
        self.customHeaderName = header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "X-API-Key" : header
        self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        self.createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }

    static func makeSlug(from raw: String) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var result = ""
        result.reserveCapacity(min(lowered.count, 24))
        var lastWasUnderscore = false
        for scalar in lowered.unicodeScalars {
            let v = scalar.value
            let isASCIIAlnum = (v >= 0x30 && v <= 0x39) || (v >= 0x61 && v <= 0x7A)
            if isASCIIAlnum {
                result.unicodeScalars.append(scalar)
                lastWasUnderscore = false
            } else if !lastWasUnderscore && !result.isEmpty {
                result.append("_")
                lastWasUnderscore = true
            }
            if result.count >= 24 {
                break
            }
        }
        while result.hasSuffix("_") {
            result.removeLast()
        }
        return result.isEmpty ? "server" : result
    }
}

// MARK: - Discovered MCP Tools & Resources

struct LCMCPToolSpec: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let serverId: String
    let serverName: String
    let exposedName: String
    let originalName: String
    let description: String
    let inputSchema: [String: LCJSONValue]

    init(
        id: String? = nil,
        serverId: String,
        serverName: String,
        exposedName: String,
        originalName: String,
        description: String,
        inputSchema: [String: LCJSONValue]
    ) {
        self.id = id ?? "\(serverId)::\(originalName)"
        self.serverId = serverId
        self.serverName = serverName
        self.exposedName = exposedName
        self.originalName = originalName
        self.description = description
        self.inputSchema = inputSchema
    }
}

struct LCMCPResourceSpec: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let serverId: String
    let uri: String
    let name: String
    let description: String
    let mimeType: String?

    init(
        id: String? = nil,
        serverId: String,
        uri: String,
        name: String,
        description: String = "",
        mimeType: String? = nil
    ) {
        self.id = id ?? "\(serverId)::\(uri)"
        self.serverId = serverId
        self.uri = uri
        self.name = name
        self.description = description
        self.mimeType = mimeType
    }
}

// MARK: - Connection State

enum LCMCPConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(toolCount: Int, resourceCount: Int)
    case error(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var isConnecting: Bool {
        if case .connecting = self { return true }
        return false
    }

    var errorMessage: String? {
        if case .error(let message) = self { return message }
        return nil
    }

    var statusSummary: String {
        switch self {
        case .disconnected:
            return "Disconnected"
        case .connecting:
            return "Connecting…"
        case .connected(let toolCount, let resourceCount):
            if resourceCount > 0 {
                return "\(toolCount) tool\(toolCount == 1 ? "" : "s"), \(resourceCount) resource\(resourceCount == 1 ? "" : "s")"
            }
            return "\(toolCount) tool\(toolCount == 1 ? "" : "s")"
        case .error(let message):
            return message
        }
    }
}

// MARK: - Live Web Search Configuration

enum LCWebSearchProviderKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case duckDuckGo = "duckduckgo"
    case brave = "brave"
    case tavily = "tavily"
    case exa = "exa"
    case serper = "serper"
    case searxng = "searxng"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .duckDuckGo:
            return "DuckDuckGo (Built-in, Free)"
        case .brave:
            return "Brave Search API"
        case .tavily:
            return "Tavily Search API"
        case .exa:
            return "Exa Neural Search"
        case .serper:
            return "Serper (Google Search)"
        case .searxng:
            return "SearXNG (Self-Hosted)"
        }
    }

    var shortName: String {
        switch self {
        case .duckDuckGo: return "DuckDuckGo"
        case .brave: return "Brave"
        case .tavily: return "Tavily"
        case .exa: return "Exa"
        case .serper: return "Serper"
        case .searxng: return "SearXNG"
        }
    }

    var descriptionText: String {
        switch self {
        case .duckDuckGo:
            return "Works out of the box with zero API key, with automatic Wikipedia & StackOverflow fallback."
        case .brave:
            return "Independent web index via Brave Search REST API (requires X-Subscription-Token key)."
        case .tavily:
            return "AI-optimized search snippets & optional answers via Tavily API."
        case .exa:
            return "Semantic neural web search via Exa API."
        case .serper:
            return "Google Search SERP results via Serper.dev API."
        case .searxng:
            return "Query your own LAN/Tailscale or HTTPS SearXNG JSON instance."
        }
    }

    var requiresAPIKey: Bool {
        switch self {
        case .duckDuckGo, .searxng:
            return false
        case .brave, .tavily, .exa, .serper:
            return true
        }
    }

    var supportsOptionalAPIKey: Bool {
        self == .searxng
    }

    var requiresBaseURL: Bool {
        self == .searxng
    }

    var apiKeyPlaceholder: String {
        switch self {
        case .duckDuckGo: return ""
        case .brave: return "BSA..."
        case .tavily: return "tvly-..."
        case .exa: return "exa-..."
        case .serper: return "Serper API key"
        case .searxng: return "Optional Bearer token"
        }
    }
}

struct LCWebSearchConfig: Codable, Equatable, Sendable {
    var provider: LCWebSearchProviderKind
    var customBaseURL: String
    var defaultMaxResults: Int

    init(
        provider: LCWebSearchProviderKind = .duckDuckGo,
        customBaseURL: String = "",
        defaultMaxResults: Int = 6
    ) {
        self.provider = provider
        self.customBaseURL = customBaseURL
        self.defaultMaxResults = min(max(1, defaultMaxResults), 15)
    }

    enum CodingKeys: String, CodingKey {
        case provider
        case customBaseURL
        case defaultMaxResults
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.provider = try container.decodeIfPresent(LCWebSearchProviderKind.self, forKey: .provider) ?? .duckDuckGo
        self.customBaseURL = try container.decodeIfPresent(String.self, forKey: .customBaseURL) ?? ""
        let rawMax = try container.decodeIfPresent(Int.self, forKey: .defaultMaxResults) ?? 6
        self.defaultMaxResults = min(max(1, rawMax), 15)
    }
}
