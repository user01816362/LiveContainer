//
//  LCMCPClientManager+SchemaAndParsing.swift
//  LiveContainerSwiftUI
//
//  MCP JSON-RPC/SSE response parsing, tool schema sanitization, result parsing, and auth/URL helpers.
//

import CryptoKit
import Foundation

extension LCMCPClientManager {
    nonisolated static func parseJSONRPCBody(data: Data, expectedID: Int) throws -> [String: Any] {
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

    nonisolated static func parseSSEJSONRPCMessage(data: Data, expectedID: Int) throws -> [String: Any] {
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

    nonisolated static func extractJSONRPCResult(from message: [String: Any]) throws -> [String: Any] {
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

    nonisolated static func jsonRPCIDMatches(_ rawID: Any?, expected: Int) -> Bool {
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

    nonisolated static func extractSessionId(from response: HTTPURLResponse) -> String? {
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

    nonisolated static func buildToolSpecs(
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

    nonisolated static func buildResourceSpecs(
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

    nonisolated static func parseToolCallResult(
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

    nonisolated static func validatedServerURL(_ server: LCMCPServerConfig) throws -> URL {
        do {
            return try LCAgentWebTools.validateSafeExternalURL(server.url)
        } catch {
            throw LCMCPClientError.invalidEndpoint(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    nonisolated static func validateAuthTokenPresence(server: LCMCPServerConfig, token: String?) throws {
        guard server.authMode.requiresToken else { return }
        let cleaned = LCAgentKeychain.sanitizeSecret(token ?? "")
        guard !cleaned.isEmpty else {
            throw LCMCPClientError.missingAuthToken(server.name)
        }
    }

    nonisolated static func applyAuthHeaders(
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

    nonisolated static func scrubErrorMessage(_ raw: String, token: String?) -> String {
        var scrubbed = LCAgentKeychain.scrubSecrets(from: raw)
        if let token {
            let cleaned = LCAgentKeychain.sanitizeSecret(token)
            if !cleaned.isEmpty {
                scrubbed = scrubbed.replacingOccurrences(of: cleaned, with: "[REDACTED]")
            }
        }
        return scrubbed
    }

    nonisolated static func truncateText(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n… [truncated to \(limit) chars of \(text.count) chars]"
    }
}
