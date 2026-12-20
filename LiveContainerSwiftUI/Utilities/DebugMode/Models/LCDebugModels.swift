//
//  LCDebugModels.swift
//  LiveContainerSwiftUI
//
//  Core telemetry, console, session, UI automation, hierarchy, and filter models for Debug Studio.
//

import Foundation

struct LCDebugLogEntry: Identifiable, Decodable, Hashable, Equatable, Sendable {
    let id: String
    let timestamp: Double?
    let stream: String
    let level: String?
    let subsystem: String?
    let category: String?
    let text: String

    var effectiveLevel: String {
        if let level, !level.isEmpty { return level }
        if stream == "stderr" || stream == "crash" { return "error" }
        return "info"
    }

    var isErrorLike: Bool {
        stream == "stderr" || stream == "crash" || effectiveLevel == "error" || effectiveLevel == "fault"
    }
}

struct LCDebugUIEventEntry: Identifiable, Decodable, Hashable, Equatable, Sendable {
    let id: String
    let timestamp: Double?
    let kind: String
    let title: String
    let detail: String
    let target: String
    let viewController: String
    let window: String
}

struct LCDebugSelectedView: Identifiable, Decodable, Hashable, Equatable, Sendable {
    var id: String {
        "\(viewClass)|\(viewController)|\(frame)|\(bounds)|\(tag)|\(accessibilityIdentifier)"
    }
    let viewClass: String
    let viewController: String
    let windowClass: String?
    let frame: String
    let bounds: String
    let accessibilityIdentifier: String
    let accessibilityLabel: String
    let alpha: Double
    let hidden: Bool
    let tag: Int
    let backgroundColor: String
    let subviewCount: Int
    let constraintsCount: Int?
    let isSwiftUI: Bool?
    let responderChain: [String]?

    enum CodingKeys: String, CodingKey {
        case viewClass = "class"
        case viewController
        case windowClass
        case frame
        case bounds
        case accessibilityIdentifier
        case accessibilityLabel
        case alpha
        case hidden
        case tag
        case backgroundColor
        case subviewCount
        case constraintsCount
        case isSwiftUI
        case responderChain
    }
}

struct LCDebugStatusSnapshot: Decodable, Sendable {
    let pid: Int?
    let bundleId: String?
    let localPort: Int?
    let lanPort: Int?
    let lanEnabled: Bool?
    let lanIP: String?
    let authToken: String?
    let cpuPercent: Double?
    let memoryMB: Double?
    let fps: Int?
    let threadCount: Int?
    let isJIT: Bool?
    let xrayEnabled: Bool?
    let tapInspectEnabled: Bool?
    let notificationMonitorEnabled: Bool?
    let networkPaused: Bool?
    let networkRedactSensitive: Bool?
    let selectedView: LCDebugSelectedView?
}

// MARK: - Agent-Ready Automation & Test Introspection Models

struct LCDebugAccessibilityElement: Codable, Sendable, Equatable, Identifiable {
    var id: Int { index }
    let index: Int
    let role: String
    let label: String
    let identifier: String?
    let value: String?
    let frame: [Double]
    let enabled: Bool
    let interactive: Bool
}

struct LCDebugScreenshotResult: Codable, Sendable, Equatable {
    let ok: Bool
    let width: Int
    let height: Int
    let scale: Double
    let pngBase64: String
    let elements: [LCDebugAccessibilityElement]?
    let mimeType: String?
    let pointWidth: Double?
    let pointHeight: Double?
    let keyboardVisible: Bool?

    enum CodingKeys: String, CodingKey {
        case ok, width, height, scale, pngBase64, elements
        case mimeType, pointWidth, pointHeight, keyboardVisible
    }

    init(
        ok: Bool,
        width: Int,
        height: Int,
        scale: Double,
        pngBase64: String,
        elements: [LCDebugAccessibilityElement]? = nil,
        mimeType: String? = nil,
        pointWidth: Double? = nil,
        pointHeight: Double? = nil,
        keyboardVisible: Bool? = nil
    ) {
        self.ok = ok
        self.width = width
        self.height = height
        self.scale = scale
        self.pngBase64 = pngBase64
        self.elements = elements
        self.mimeType = mimeType
        self.pointWidth = pointWidth
        self.pointHeight = pointHeight
        self.keyboardVisible = keyboardVisible
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c.decodeIfPresent(Bool.self, forKey: .ok)) ?? false
        width = (try? c.decodeIfPresent(Int.self, forKey: .width)) ?? 0
        height = (try? c.decodeIfPresent(Int.self, forKey: .height)) ?? 0
        scale = (try? c.decodeIfPresent(Double.self, forKey: .scale)) ?? 1.0
        pngBase64 = (try? c.decodeIfPresent(String.self, forKey: .pngBase64)) ?? ""
        elements = try? c.decodeIfPresent([LCDebugAccessibilityElement].self, forKey: .elements)
        mimeType = try? c.decodeIfPresent(String.self, forKey: .mimeType)
        pointWidth = try? c.decodeIfPresent(Double.self, forKey: .pointWidth)
        pointHeight = try? c.decodeIfPresent(Double.self, forKey: .pointHeight)
        keyboardVisible = try? c.decodeIfPresent(Bool.self, forKey: .keyboardVisible)
    }
}

struct LCDebugDriveStep: Codable, Sendable, Equatable {
    let action: String
    let index: Int?
    let label: String?
    let text: String?
    let direction: String?
    let ms: Int?
    let clear: Bool?
    let x: Double?
    let y: Double?

    init(
        action: String,
        index: Int? = nil,
        label: String? = nil,
        text: String? = nil,
        direction: String? = nil,
        ms: Int? = nil,
        clear: Bool? = nil,
        x: Double? = nil,
        y: Double? = nil
    ) {
        self.action = action
        self.index = index
        self.label = label
        self.text = text
        self.direction = direction
        self.ms = ms
        self.clear = clear
        self.x = x
        self.y = y
    }
}

struct LCDebugDriveStepResult: Codable, Sendable, Equatable {
    let index: Int
    let action: String
    let ok: Bool
    let detail: String?
}

struct LCDebugDriveResult: Codable, Sendable, Equatable {
    let ok: Bool
    let results: [LCDebugDriveStepResult]
    let elements: [LCDebugAccessibilityElement]?
    let keyboardVisible: Bool?

    enum CodingKeys: String, CodingKey {
        case ok, results, elements, keyboardVisible
    }

    init(
        ok: Bool,
        results: [LCDebugDriveStepResult],
        elements: [LCDebugAccessibilityElement]? = nil,
        keyboardVisible: Bool? = nil
    ) {
        self.ok = ok
        self.results = results
        self.elements = elements
        self.keyboardVisible = keyboardVisible
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        results = (try? c.decode([LCDebugDriveStepResult].self, forKey: .results)) ?? []
        elements = try? c.decodeIfPresent([LCDebugAccessibilityElement].self, forKey: .elements)
        keyboardVisible = try? c.decodeIfPresent(Bool.self, forKey: .keyboardVisible)
    }
}

private enum LCDebugFlexibleJSONScalar: Decodable, Sendable {
    case string(String)
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case array([LCDebugFlexibleJSONScalar])
    case object([String: LCDebugFlexibleJSONScalar])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([LCDebugFlexibleJSONScalar].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: LCDebugFlexibleJSONScalar].self) {
            self = .object(obj)
        } else {
            self = .null
        }
    }

    var stringValue: String {
        switch self {
        case .string(let s):
            return s
        case .bool(let b):
            return b ? "true" : "false"
        case .int(let i):
            return String(i)
        case .double(let d):
            if d.rounded() == d, d >= Double(Int64.min), d <= Double(Int64.max) {
                return String(Int64(d))
            }
            return String(d)
        case .array(let arr):
            return "[" + arr.map(\.stringValue).joined(separator: ", ") + "]"
        case .object(let obj):
            let pairs = obj.keys.sorted().map { "\($0)=\(obj[$0]?.stringValue ?? "")" }
            return "{" + pairs.joined(separator: ", ") + "}"
        case .null:
            return ""
        }
    }
}

struct LCDebugTestEventsResult: Codable, Sendable, Equatable {
    let ok: Bool
    let available: Bool
    let events: [[String: String]]

    enum CodingKeys: String, CodingKey {
        case ok, available, events
    }

    init(ok: Bool, available: Bool, events: [[String: String]]) {
        self.ok = ok
        self.available = available
        self.events = events
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        available = (try? c.decode(Bool.self, forKey: .available)) ?? false

        if let typed = try? c.decode([[String: String]].self, forKey: .events) {
            events = typed
        } else if let flexibleObjects = try? c.decode([[String: LCDebugFlexibleJSONScalar]].self, forKey: .events) {
            events = flexibleObjects.map { dict in
                var coerced: [String: String] = [:]
                coerced.reserveCapacity(dict.count)
                for (k, v) in dict {
                    coerced[k] = v.stringValue
                }
                return coerced
            }
        } else if let lines = try? c.decode([String].self, forKey: .events) {
            let lineDecoder = JSONDecoder()
            events = lines.map { line in
                if let data = line.data(using: .utf8),
                   let parsed = try? lineDecoder.decode([String: LCDebugFlexibleJSONScalar].self, from: data) {
                    var coerced: [String: String] = [:]
                    coerced.reserveCapacity(parsed.count)
                    for (k, v) in parsed {
                        coerced[k] = v.stringValue
                    }
                    return coerced
                }
                return ["raw": line]
            }
        } else {
            events = []
        }
    }
}

enum LCDebugClientError: LocalizedError, Sendable, Equatable {
    case notConnected
    case invalidURL
    case httpStatus(Int, String?)
    case encodingFailed
    case decodingFailed(String)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Debug Studio is not connected to the guest Debug Agent."
        case .invalidURL:
            return "Failed to construct Debug Agent request URL."
        case .httpStatus(let code, let body):
            if let body, !body.isEmpty {
                return "Debug Agent returned HTTP \(code): \(body)"
            }
            return "Debug Agent returned HTTP \(code)."
        case .encodingFailed:
            return "Failed to encode Debug Agent request payload."
        case .decodingFailed(let detail):
            return "Failed to decode Debug Agent response: \(detail)"
        }
    }
}

// MARK: - View Hierarchy Parsed Tree

struct LCDebugHierarchyNode: Identifiable, Hashable, Equatable, Sendable {
    let id: String
    let className: String
    let frame: String
    let isHidden: Bool
    let alpha: Double
    let viewController: String?
    let accessibilityId: String?
    let children: [LCDebugHierarchyNode]

    var isDimmed: Bool {
        isHidden || alpha < 0.05
    }
}

struct LCDebugHierarchyWindow: Identifiable, Hashable, Equatable, Sendable {
    let id: String
    let windowClass: String
    let windowLevel: Double
    let isKeyWindow: Bool
    let frame: String
    let rootViewController: String
    let rootNode: LCDebugHierarchyNode?
}

enum LCDebugInspectorTab: String, CaseIterable, Identifiable, Sendable {
    case console = "Console"
    case network = "Network"
    case events = "Events"
    case hierarchy = "Hierarchy"
    case runtime = "Runtime"
    case sandbox = "Sandbox"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .console: return "terminal.fill"
        case .network: return "network"
        case .events: return "cursorarrow.click.2"
        case .hierarchy: return "square.3.layers.3d"
        case .runtime: return "shippingbox.fill"
        case .sandbox: return "folder.fill"
        }
    }
}

enum LCDebugDrawerDetent: String, CaseIterable, Sendable {
    case collapsed
    case docked
    case expanded
}

enum LCDebugNetworkStatusFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case inFlight = "Live"
    case ok2xx = "2xx"
    case redir3xx = "3xx"
    case errors = "Errors"

    var id: String { rawValue }
}

enum LCDebugNetworkTypeFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case urlsession = "URLSession"
    case graphql = "GraphQL"
    case webview = "WebView"
    case websocket = "WebSocket"
    case json = "JSON"
    case media = "Media"

    var id: String { rawValue }
}

enum LCDebugLogStreamFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case stdio = "Stdio"
    case nslog = "NSLog"
    case oslog = "OSLog"
    case webview = "Web"
    case errors = "Errors"

    var id: String { rawValue }
}

enum LCDebugUIEventKindFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case touch = "Touch"
    case action = "Action"
    case vc = "VC"
    case nav = "Nav"
    case modal = "Modal"
    case tab = "Tab"
    case window = "Window"
    case notification = "Notif"

    var id: String { rawValue }
}
