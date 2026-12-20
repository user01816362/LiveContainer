//
//  LCJSONValueAndToolModels.swift
//  LiveContainerSwiftUI
//
//  JSON schema value representation, tool definitions, streaming events, and agent error taxonomy.
//

import Foundation

// MARK: - JSON Value & Tool Definitions

enum LCJSONValue: Codable, Equatable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([LCJSONValue])
    case object([String: LCJSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([LCJSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: LCJSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }

    func toFoundationObject() -> Any {
        switch self {
        case .string(let value):
            return value
        case .int(let value):
            return value
        case .double(let value):
            return value
        case .bool(let value):
            return value
        case .array(let values):
            return values.map { $0.toFoundationObject() }
        case .object(let dict):
            return dict.mapValues { $0.toFoundationObject() }
        case .null:
            return NSNull()
        }
    }

    static func fromFoundationObject(_ object: Any) -> LCJSONValue {
        switch object {
        case is NSNull:
            return .null
        case let string as String:
            return .string(string)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            if CFNumberIsFloatType(number) {
                return .double(number.doubleValue)
            }
            return .int(number.intValue)
        case let array as [Any]:
            return .array(array.map { fromFoundationObject($0) })
        case let dict as [String: Any]:
            return .object(dict.mapValues { fromFoundationObject($0) })
        default:
            return .string(String(describing: object))
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let value): return value
        case .double(let value):
            guard value.isFinite, value >= -9223372036854775808.0, value < 9223372036854775808.0 else {
                return nil
            }
            return Int(value)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var arrayValue: [LCJSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: LCJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

enum LCAgentToolExecutionMode: String, Codable, Equatable, Hashable, Sendable {
    case parallelReadOnly
    case serialMutating
    case interactive
}

enum LCAgentToolGroup: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case core
    case binaryRE = "binary_re"
    case debugRuntime = "debug_runtime"
    case appOpsContainers = "app_ops_containers"
    case studioIDE = "studio_ide"
    case linuxCLI = "linux_cli"
    case selfSigner = "self_signer"
}

struct LCAgentToolDefinition: Sendable {
    let name: String
    let description: String
    let inputSchema: [String: LCJSONValue]
    let executionMode: LCAgentToolExecutionMode
    let group: LCAgentToolGroup
    let deferLoading: Bool

    init(
        name: String,
        description: String,
        inputSchema: [String: LCJSONValue],
        executionMode: LCAgentToolExecutionMode = .serialMutating,
        group: LCAgentToolGroup = .core,
        deferLoading: Bool = false
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.executionMode = executionMode
        self.group = group
        self.deferLoading = deferLoading
    }
}

// MARK: - Streaming Events & Errors

enum LCAgentErrorKind: String, Codable, Equatable, Sendable {
    case auth
    case invalidURL
    case modelNotFound
    case rateLimited
    case contextFull
    case network
    case serverError
    case cancelled
    case other
}

enum LCAgentStreamEvent: Sendable {
    case textDelta(String)
    case thinkingDelta(String)
    case toolInputDelta(id: String, name: String, partialJSON: String)
    case retryStatus(attempt: Int, delaySeconds: Double, reason: String)
    case completedTurn(blocks: [LCAgentContentBlock], usage: LCAgentTokenUsage, stopReason: String)
}

enum LCAgentError: LocalizedError, Sendable {
    case missingAPIKey(LCAgentProviderKind)
    case invalidEndpointURL(String)
    case httpError(Int, String)
    case networkError(String)
    case cancelled
    case contextWindowExceeded
    case appleOnDeviceUnavailable(String)
    case oauthError(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey(let provider):
            return "Missing API key for \(provider.displayName). Add your key in Agent Provider Settings."
        case .invalidEndpointURL(let detail):
            return "Invalid endpoint URL: \(detail)"
        case .httpError(let statusCode, let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "Provider request failed with HTTP \(statusCode)."
            }
            return "HTTP \(statusCode): \(trimmed)"
        case .networkError(let message):
            return "Network error: \(message)"
        case .cancelled:
            return "Agent turn was cancelled."
        case .contextWindowExceeded:
            return "The conversation exceeded the model's context window. Start a new session or compact history."
        case .appleOnDeviceUnavailable(let reason):
            return "Apple On-Device model unavailable: \(reason)"
        case .oauthError(let message):
            return "OAuth authentication failed: \(message)"
        }
    }

    var errorKind: LCAgentErrorKind {
        switch self {
        case .missingAPIKey, .oauthError:
            return .auth
        case .invalidEndpointURL:
            return .invalidURL
        case .httpError(let statusCode, let message):
            switch statusCode {
            case 401, 403:
                return .auth
            case 404:
                return .modelNotFound
            case 429:
                return .rateLimited
            case 413:
                return .contextFull
            case 500...599:
                return .serverError
            default:
                return Self.classifyErrorKind(fromMessage: message)
            }
        case .networkError(let message):
            let inferred = Self.classifyErrorKind(fromMessage: message)
            return inferred == .other ? .network : inferred
        case .cancelled:
            return .cancelled
        case .contextWindowExceeded:
            return .contextFull
        case .appleOnDeviceUnavailable:
            return .other
        }
    }

    static func classifyErrorKind(from error: Error) -> LCAgentErrorKind {
        if let agentError = error as? LCAgentError {
            return agentError.errorKind
        }
        if error is CancellationError {
            return .cancelled
        }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled {
                return .cancelled
            }
            if urlError.code == .badURL || urlError.code == .unsupportedURL {
                return .invalidURL
            }
            return .network
        }
        return classifyErrorKind(fromMessage: error.localizedDescription)
    }

    static func classifyErrorKind(fromMessage message: String) -> LCAgentErrorKind {
        let lower = message.lowercased()
        if lower.contains("cancel") {
            return .cancelled
        }
        if lower.contains("invalid endpoint")
            || lower.contains("invalid url")
            || lower.contains("malformed url")
            || lower.contains("unsupported scheme")
            || lower.contains("url must start with")
            || lower.contains("insecure http://") {
            return .invalidURL
        }
        if lower.contains("401")
            || lower.contains("403")
            || lower.contains("missing api key")
            || lower.contains("invalid api key")
            || lower.contains("incorrect api key")
            || lower.contains("unauthorized")
            || lower.contains("forbidden")
            || lower.contains("authentication")
            || lower.contains("oauth")
            || lower.contains("waf")
            || lower.contains("cloudflare")
            || lower.contains("access denied") {
            return .auth
        }
        if lower.contains("context window")
            || lower.contains("context_length_exceeded")
            || lower.contains("maximum context length")
            || lower.contains("too many tokens")
            || lower.contains("prompt is too long")
            || lower.contains("token count exceeds")
            || lower.contains("request too large") {
            return .contextFull
        }
        if lower.contains("429")
            || lower.contains("rate limit")
            || lower.contains("rate_limit")
            || lower.contains("too many requests")
            || lower.contains("quota exceeded") {
            return .rateLimited
        }
        if lower.contains("model not found")
            || lower.contains("model_not_found")
            || lower.contains("does not exist")
            || lower.contains("404") {
            return .modelNotFound
        }
        if lower.contains("500")
            || lower.contains("502")
            || lower.contains("503")
            || lower.contains("504")
            || lower.contains("529")
            || lower.contains("internal server error")
            || lower.contains("bad gateway")
            || lower.contains("service unavailable")
            || lower.contains("gateway timeout")
            || lower.contains("overloaded") {
            return .serverError
        }
        if lower.contains("network")
            || lower.contains("offline")
            || lower.contains("timed out")
            || lower.contains("timeout")
            || lower.contains("could not connect")
            || lower.contains("cannot connect")
            || lower.contains("connection refused")
            || lower.contains("connection lost")
            || lower.contains("dns")
            || lower.contains("host")
            || lower.contains("tls")
            || lower.contains("ssl")
            || lower.contains("not connected to the internet") {
            return .network
        }
        return .other
    }
}
