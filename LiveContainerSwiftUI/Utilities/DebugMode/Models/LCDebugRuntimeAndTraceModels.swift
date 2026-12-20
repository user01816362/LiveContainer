//
//  LCDebugRuntimeAndTraceModels.swift
//  LiveContainerSwiftUI
//
//  Runtime inspector, method tracer, script events, diagnostics, and memory peek models.
//

import Foundation

// MARK: - Runtime Inspector, Method Tracer & Memory Peek Models

struct LCDebugDylibRichEntry: Identifiable, Decodable, Hashable, Equatable, Sendable {
    var id: String { "\(index)-\(base)" }
    let index: Int
    let base: String
    let slide: String?
    let uuid: String?
    let path: String
    let name: String
    let isSystem: Bool
}

struct LCDebugMethodDetail: Decodable, Hashable, Equatable, Sendable {
    let selector: String
    let kind: String?
    let signature: String?
    let typeEncoding: String?
    let imp: String?
    let image: String?
    let offset: String?
    let symbol: String?
}

struct LCDebugPropertyDetail: Decodable, Hashable, Equatable, Sendable {
    let name: String
    let attributes: String?
}

struct LCDebugIvarDetail: Decodable, Hashable, Equatable, Sendable {
    let name: String
    let typeEncoding: String?
    let offset: Int?
    let offsetHex: String?
}

struct LCDebugRichClassDetail: Decodable, Equatable, Sendable {
    let className: String?
    let superclassName: String?
    let image: String?
    let instanceSize: Int?
    let protocols: [String]?
    let methods: [String]?
    let instanceMethods: [LCDebugMethodDetail]?
    let classMethods: [LCDebugMethodDetail]?
    let properties: [String]?
    let propertyDetails: [LCDebugPropertyDetail]?
    let ivars: [String]?
    let ivarDetails: [LCDebugIvarDetail]?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case className = "class"
        case superclassName = "superclass"
        case image
        case instanceSize
        case protocols
        case methods
        case instanceMethods
        case classMethods
        case properties
        case propertyDetails
        case ivars
        case ivarDetails
        case error
    }
}

struct LCDebugTraceHookInfo: Identifiable, Decodable, Hashable, Equatable, Sendable {
    var id: String { key }
    let key: String
    let className: String
    let selector: String
    let signature: String
    let isClassMethod: Bool
    let typeEncoding: String
    let hitCount: Int
    let startedAt: Double?
}

struct LCDebugTraceEventEntry: Identifiable, Decodable, Hashable, Equatable, Sendable {
    let id: String
    let timestamp: Double?
    let thread: String
    let isMainThread: Bool
    let signature: String
    let className: String
    let selector: String
    let isClassMethod: Bool
    let args: [String]
    let returnValue: String
    let durationMs: Double
    let backtrace: [String]
}

struct LCDebugScriptEventEntry: Identifiable, Decodable, Hashable, Equatable, Sendable {
    let id: String
    let scriptId: String?
    let hookId: String?
    let timestamp: Double?
    let level: String
    let kind: String?
    let message: String
    let detail: String?
    let thread: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case scriptId
        case script_id
        case hookId
        case hook_id
        case timestamp
        case ts
        case level
        case kind
        case type
        case message
        case text
        case summary
        case error
        case trace
        case detail
        case payload
        case thread
    }

    init(
        id: String = UUID().uuidString,
        scriptId: String? = nil,
        hookId: String? = nil,
        timestamp: Double? = nil,
        level: String = "log",
        kind: String? = nil,
        message: String,
        detail: String? = nil,
        thread: String? = nil
    ) {
        self.id = id
        self.scriptId = scriptId
        self.hookId = hookId
        self.timestamp = timestamp
        self.level = level
        self.kind = kind
        self.message = message
        self.detail = detail
        self.thread = thread
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedId = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        self.id = decodedId.isEmpty ? UUID().uuidString : decodedId
        self.scriptId = (try? c.decodeIfPresent(String.self, forKey: .scriptId))
            ?? (try? c.decodeIfPresent(String.self, forKey: .script_id))
        let decodedHookId = ((try? c.decodeIfPresent(String.self, forKey: .hookId))
            ?? (try? c.decodeIfPresent(String.self, forKey: .hook_id)))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.hookId = (decodedHookId?.isEmpty == false) ? decodedHookId : nil
        self.timestamp = (try? c.decodeIfPresent(Double.self, forKey: .timestamp))
            ?? (try? c.decodeIfPresent(Double.self, forKey: .ts))

        let decodedKind = ((try? c.decodeIfPresent(String.self, forKey: .kind))
            ?? (try? c.decodeIfPresent(String.self, forKey: .type)))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.kind = (decodedKind?.isEmpty == false) ? decodedKind : nil
        let normalizedKind = decodedKind?.lowercased() ?? ""

        let decodedLevel = ((try? c.decodeIfPresent(String.self, forKey: .level)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let decodedMsg = ((try? c.decodeIfPresent(String.self, forKey: .message))
            ?? (try? c.decodeIfPresent(String.self, forKey: .text))
            ?? (try? c.decodeIfPresent(String.self, forKey: .summary))
            ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let decodedError = (try? c.decodeIfPresent(String.self, forKey: .error))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let decodedTrace = try? c.decodeIfPresent(LCJSONValue.self, forKey: .trace)
        let rawDetail = ((try? c.decodeIfPresent(String.self, forKey: .detail))
            ?? (try? c.decodeIfPresent(String.self, forKey: .payload)))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let decodedThread = (try? c.decodeIfPresent(String.self, forKey: .thread))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if normalizedKind == "error" {
            self.level = "error"
            let primaryError = (decodedError?.isEmpty == false) ? decodedError! : decodedMsg
            self.message = primaryError.isEmpty ? "Script error" : primaryError
            var detailParts: [String] = []
            if let h = self.hookId {
                detailParts.append("hook=\(h)")
            }
            if let rawDetail, !rawDetail.isEmpty {
                detailParts.append(rawDetail)
            } else if !decodedMsg.isEmpty, let decodedError, !decodedError.isEmpty, decodedMsg != decodedError {
                detailParts.append(decodedMsg)
            }
            self.detail = detailParts.isEmpty ? nil : detailParts.joined(separator: " | ")
            self.thread = (decodedThread?.isEmpty == false) ? decodedThread : nil
        } else if normalizedKind == "trace" {
            self.level = decodedLevel.isEmpty ? "trace" : decodedLevel
            let summary = Self.formatTraceEvent(decodedTrace, hookId: self.hookId)
            self.message = !decodedMsg.isEmpty ? decodedMsg : summary.message
            if let rawDetail, !rawDetail.isEmpty {
                self.detail = rawDetail
            } else {
                self.detail = summary.detail
            }
            let resolvedThread = (decodedThread?.isEmpty == false) ? decodedThread : summary.thread
            self.thread = (resolvedThread?.isEmpty == false) ? resolvedThread : nil
        } else {
            self.level = decodedLevel.isEmpty
                ? ((decodedError?.isEmpty == false) ? "error" : "log")
                : decodedLevel
            if !decodedMsg.isEmpty {
                self.message = decodedMsg
            } else if let decodedError, !decodedError.isEmpty {
                self.message = decodedError
            } else if let decodedTrace {
                let summary = Self.formatTraceEvent(decodedTrace, hookId: self.hookId)
                self.message = summary.message
            } else if let rawDetail, !rawDetail.isEmpty {
                self.message = rawDetail
            } else if let kind = self.kind, !kind.isEmpty {
                self.message = "[\(kind)]"
            } else {
                self.message = "(script event)"
            }
            if let rawDetail, !rawDetail.isEmpty {
                self.detail = rawDetail
            } else if let h = self.hookId {
                self.detail = "hook=\(h)"
            } else {
                self.detail = nil
            }
            self.thread = (decodedThread?.isEmpty == false) ? decodedThread : nil
        }
    }

    private static func formatTraceEvent(
        _ trace: LCJSONValue?,
        hookId: String?
    ) -> (message: String, detail: String?, thread: String?) {
        guard let trace else {
            let msg = hookId.map { "Trace hit (\($0))" } ?? "Trace hit"
            return (msg, hookId.map { "hook=\($0)" }, nil)
        }

        if let obj = trace.objectValue {
            let signature = obj["signature"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let className = obj["className"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let selector = obj["selector"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let returnValue = obj["returnValue"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let durationMs = obj["durationMs"]?.doubleValue
            let thread = obj["thread"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let argsList = obj["args"]?.arrayValue ?? []

            let callName: String
            if !signature.isEmpty {
                callName = signature
            } else if !className.isEmpty || !selector.isEmpty {
                callName = [className, selector].filter { !$0.isEmpty }.joined(separator: " ")
            } else if let hookId {
                callName = "Trace hit (\(hookId))"
            } else {
                callName = "Trace hit"
            }

            var message = callName
            if !returnValue.isEmpty {
                message += " -> \(returnValue)"
            }
            if let durationMs {
                message += String(format: " (%.3fms)", durationMs)
            }

            var detailParts: [String] = []
            if let hookId {
                detailParts.append("hook=\(hookId)")
            }
            if !argsList.isEmpty {
                let formattedArgs = argsList.prefix(6).map { compactJSONSummary($0) }.joined(separator: ", ")
                let overflow = argsList.count > 6 ? ", …(+\(argsList.count - 6))" : ""
                detailParts.append("args=[\(formattedArgs)\(overflow)]")
            }
            if let thread, !thread.isEmpty {
                detailParts.append("thread=\(thread)")
            }
            if detailParts.isEmpty && !obj.isEmpty {
                detailParts.append(compactJSONSummary(trace))
            }

            return (
                message: message,
                detail: detailParts.isEmpty ? nil : detailParts.joined(separator: " | "),
                thread: thread
            )
        }

        let compact = compactJSONSummary(trace)
        let msg = compact.isEmpty ? (hookId.map { "Trace hit (\($0))" } ?? "Trace hit") : compact
        return (msg, hookId.map { "hook=\($0)" }, nil)
    }

    private static func compactJSONSummary(_ value: LCJSONValue) -> String {
        switch value {
        case .string(let s):
            return s.count > 120 ? String(s.prefix(120)) + "…" : s
        case .int(let i):
            return String(i)
        case .double(let d):
            return String(d)
        case .bool(let b):
            return b ? "true" : "false"
        case .null:
            return "null"
        case .array(let arr):
            let items = arr.prefix(6).map { compactJSONSummary($0) }.joined(separator: ", ")
            return "[\(items)\(arr.count > 6 ? ", …" : "")]"
        case .object(let dict):
            let pairs = dict.keys.sorted().prefix(8).map { "\($0)=\(compactJSONSummary(dict[$0] ?? .null))" }
            return "{\(pairs.joined(separator: ", "))\(dict.count > 8 ? ", …" : "")}"
        }
    }
}

struct LCDebugTraceSnapshot: Decodable, Equatable, Sendable {
    let ok: Bool?
    let activeTraces: [LCDebugTraceHookInfo]?
    let events: [LCDebugTraceEventEntry]?
    let error: String?
}

struct LCDebugTraceMutationResult: Decodable, Equatable, Sendable {
    let ok: Bool
    let trace: LCDebugTraceHookInfo?
    let stopped: Int?
    let activeTraces: [LCDebugTraceHookInfo]?
    let error: String?
}

struct LCDebugMemoryPeekResult: Decodable, Equatable, Sendable {
    let ok: Bool
    let address: String?
    let length: Int?
    let bytesRead: Int?
    let hex: String?
    let ascii: String?
    let hexdump: String?
    let symbol: String?
    let symbolAddress: String?
    let symbolOffset: String?
    let image: String?
    let imageBase: String?
    let imageOffset: String?
    let slide: String?
    let machError: Int?
    let error: String?
}

struct LCDebugRuntimeKeychainItem: Decodable, Equatable, Sendable {
    let secClass: String?
    let account: String?
    let service: String?
    let accessGroup: String?
    let accessible: String?
    let label: String?
    let creationDate: String?
    let synchronizable: Bool?
    let value: String?
}

struct LCDebugRuntimeCookie: Decodable, Equatable, Sendable {
    let domain: String
    let name: String
    let path: String
    let isSecure: Bool
    let isHTTPOnly: Bool
    let isSessionOnly: Bool?
    let expiresDate: String?
    let value: String?
}

struct LCDebugRuntimeURLCache: Decodable, Equatable, Sendable {
    let memoryUsage: Int64
    let memoryCapacity: Int64
    let diskUsage: Int64
    let diskCapacity: Int64
}

struct LCDebugRuntimePasteboard: Decodable, Equatable, Sendable {
    let hasStrings: Bool
    let hasURLs: Bool
    let hasImages: Bool
    let numberOfItems: Int
    let changeCount: Int?
}

struct LCDebugRuntimeBundleInfo: Decodable, Equatable, Sendable {
    let bundleIdentifier: String?
    let bundleName: String?
    let displayName: String?
    let shortVersion: String?
    let bundleVersion: String?
    let executableName: String?
    let minimumOSVersion: String?
    let sdkName: String?
    let urlSchemes: [String]?
    let totalKeyCount: Int?
    let keys: [String]?
}

struct LCDebugRuntimeProcessInfo: Decodable, Equatable, Sendable {
    let processName: String?
    let processIdentifier: Int?
    let operatingSystemVersionString: String?
    let thermalState: String?
    let physicalMemory: UInt64?
    let physicalMemoryMB: Double?
    let processorCount: Int?
    let activeProcessorCount: Int?
    let lowPowerModeEnabled: Bool?
    let systemUptime: Double?
}

struct LCDebugRuntimeDiagnostics: Decodable, Equatable, Sendable {
    let ok: Bool?
    let redacted: Bool?
    let sandboxHome: String?
    let userDefaultsCount: Int?
    let keychainCountsByClass: [String: Int]?
    let keychainItems: [LCDebugRuntimeKeychainItem]?
    let cookies: [LCDebugRuntimeCookie]?
    let urlCache: LCDebugRuntimeURLCache?
    let pasteboard: LCDebugRuntimePasteboard?
    let bundleInfo: LCDebugRuntimeBundleInfo?
    let processInfo: LCDebugRuntimeProcessInfo?
}
