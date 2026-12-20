//
//  LCAgentGenerativeUIBlockView.swift
//  LiveContainerSwiftUI
//
//  Generative UI JSON renderer for AI ```ui / ```json-ui / ```jsonui blocks
//  (inspired by OpenUI & swiftui-json-render), turning structured specs into
//  native iOS 27 Liquid Glass KPI grids, progress rings/bars, interactive
//  checklists, key-value inspectors, comparison tables, callouts, timelines,
//  and badge flows with @3x PNG export.
//

import SwiftUI
import UIKit

// MARK: - Generative UI Spec Model

nonisolated struct LCAgentGenerativeUISpec: Equatable, Sendable {
    let title: String?
    let subtitle: String?
    let badge: String?
    let components: [Component]

    enum Trend: String, Equatable, Sendable {
        case up, down, neutral

        nonisolated static func parse(_ raw: String?) -> Trend {
            switch (raw ?? "").lowercased() {
            case "up", "positive", "increase", "rising", "good":
                return .up
            case "down", "negative", "decrease", "falling", "bad":
                return .down
            default:
                return .neutral
            }
        }
    }

    enum StepStatus: String, Equatable, Sendable {
        case done, inProgress, pending, failed, warning

        nonisolated static func parse(_ raw: String?) -> StepStatus {
            let norm = (raw ?? "pending")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "-", with: "_")
                .replacingOccurrences(of: " ", with: "_")
            switch norm {
            case "done", "complete", "completed", "success", "passed", "ok", "true":
                return .done
            case "in_progress", "inprogress", "running", "active", "working", "loading":
                return .inProgress
            case "failed", "fail", "error", "blocked", "danger":
                return .failed
            case "warning", "warn", "caution", "partial":
                return .warning
            default:
                return .pending
            }
        }
    }

    enum CalloutStyle: String, Equatable, Sendable {
        case info, tip, success, warning, danger

        nonisolated static func parse(_ raw: String?) -> CalloutStyle {
            switch (raw ?? "info").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "tip", "idea", "hint":
                return .tip
            case "success", "ok", "done", "positive":
                return .success
            case "warning", "warn", "caution":
                return .warning
            case "danger", "error", "critical", "alert":
                return .danger
            default:
                return .info
            }
        }

        var tint: Color {
            switch self {
            case .info: return .blue
            case .tip: return .purple
            case .success: return .green
            case .warning: return .orange
            case .danger: return .red
            }
        }

        var icon: String {
            switch self {
            case .info: return "info.circle.fill"
            case .tip: return "lightbulb.fill"
            case .success: return "checkmark.seal.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .danger: return "exclamationmark.octagon.fill"
            }
        }
    }

    struct StatItem: Identifiable, Equatable, Sendable {
        let id: String
        let label: String
        let value: String
        let delta: String?
        let trend: Trend
        let icon: String?
        let color: String?
    }

    struct ProgressItem: Identifiable, Equatable, Sendable {
        let id: String
        let label: String
        let value: Double
        let maxValue: Double
        let detail: String?
        let color: String?
        let isRing: Bool

        var fraction: Double {
            guard value.isFinite, maxValue.isFinite, maxValue > 0 else { return 0.0 }
            let ratio = value / maxValue
            guard ratio.isFinite else { return 0.0 }
            return max(0.0, min(1.0, ratio))
        }

        var percentText: String {
            let pct = (fraction * 100.0).rounded()
            guard pct.isFinite else { return "0%" }
            let clamped = max(0.0, min(100.0, pct))
            return "\(Int(clamped))%"
        }
    }

    struct StepItem: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let detail: String?
        let status: StepStatus
    }

    struct KeyValueRow: Identifiable, Equatable, Sendable {
        let id: String
        let key: String
        let value: String
        let badge: String?
        let monospaced: Bool
    }

    struct TableRow: Identifiable, Equatable, Sendable {
        let id: String
        let cells: [String]
        let highlight: Bool
    }

    struct TimelineEvent: Identifiable, Equatable, Sendable {
        let id: String
        let time: String?
        let title: String
        let detail: String?
        let status: StepStatus
    }

    struct BadgeItem: Identifiable, Equatable, Sendable {
        let id: String
        let label: String
        let icon: String?
        let color: String?
    }

    enum ComponentKind: Equatable, Sendable {
        case stats(title: String?, items: [StatItem])
        case progress(title: String?, items: [ProgressItem])
        case checklist(title: String?, items: [StepItem])
        case keyValue(title: String?, rows: [KeyValueRow])
        case table(title: String?, headers: [String], rows: [TableRow])
        case callout(style: CalloutStyle, title: String?, message: String)
        case timeline(title: String?, events: [TimelineEvent])
        case badges(title: String?, items: [BadgeItem])
        case divider(label: String?)
        case text(content: String, isMarkdown: Bool, style: String?)
    }

    struct Component: Identifiable, Equatable, Sendable {
        let id: String
        let kind: ComponentKind
    }

    // MARK: Caps & Tolerant Parser

    static let maxRawJSONUTF8Bytes = 128_000
    static let maxComponents = 24
    static let maxItemsPerComponent = 60
    static let maxTableRows = 80
    static let maxTableColumns = 12

    private static let explicitComponentTypes: Set<String> = [
        "stats", "kpi_grid", "kpi", "metrics", "stat_grid", "stat",
        "progress", "progress_ring", "progress_bar", "progress_bars", "progress_rings", "meter",
        "checklist", "steps", "tasks", "todo",
        "key_value", "spec", "specs", "kv", "inspector", "properties", "metadata",
        "table", "comparison", "grid", "matrix",
        "callout", "alert", "banner", "notice", "note",
        "timeline", "history", "events", "log",
        "badges", "tags", "chips", "pills"
    ]

    private static let shorthandComponentKeys: Set<String> = [
        "stats", "metrics", "kpis",
        "progress", "progress_bars", "progress_rings",
        "checklist", "steps", "tasks",
        "key_value", "specs", "properties",
        "table", "callout",
        "timeline", "events",
        "badges", "tags"
    ]

    nonisolated static func canAutoPromoteJSON(_ source: String) -> Bool {
        guard source.utf8.count <= maxRawJSONUTF8Bytes else { return false }
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
              let data = trimmed.data(using: .utf8),
              let rootValue = try? JSONDecoder().decode(LCJSONValue.self, from: data),
              case .object(let obj) = rootValue else {
            return false
        }

        let hasExplicitComponents = LCAgentRichJSONHelpers.arrayValue(obj["components"]).map { !$0.isEmpty } ?? false
        let hasShorthandKey = shorthandComponentKeys.contains { obj[$0] != nil }
        let hasTopLevelTable = LCAgentRichJSONHelpers.arrayValue(obj["headers"]) != nil
            && LCAgentRichJSONHelpers.arrayValue(obj["rows"]) != nil
        let hasExplicitUIType: Bool = {
            guard let rawType = LCAgentRichJSONHelpers.nonEmptyString(obj["type"] ?? obj["kind"] ?? obj["component"]) else {
                return false
            }
            let normalized = rawType
                .lowercased()
                .replacingOccurrences(of: "-", with: "_")
                .replacingOccurrences(of: " ", with: "_")
            return explicitComponentTypes.contains(normalized)
        }()

        guard hasExplicitComponents || hasShorthandKey || hasTopLevelTable || hasExplicitUIType else {
            return false
        }
        return parse(from: source) != nil
    }

    nonisolated static func parse(from rawJSON: String) -> LCAgentGenerativeUISpec? {
        guard rawJSON.utf8.count <= maxRawJSONUTF8Bytes else { return nil }
        let trimmed = rawJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")),
              let data = trimmed.data(using: .utf8),
              let rootValue = try? JSONDecoder().decode(LCJSONValue.self, from: data) else {
            return nil
        }

        switch rootValue {
        case .array(let array):
            var parsed: [Component] = []
            parsed.reserveCapacity(min(array.count, maxComponents))
            for (idx, element) in array.enumerated() {
                guard parsed.count < maxComponents else { break }
                if let component = parseComponent(element, index: idx) {
                    parsed.append(component)
                }
            }
            guard !parsed.isEmpty else { return nil }
            return LCAgentGenerativeUISpec(title: nil, subtitle: nil, badge: nil, components: parsed)

        case .object(let obj):
            let title = LCAgentRichJSONHelpers.nonEmptyString(obj["title"])
            let subtitle = LCAgentRichJSONHelpers.nonEmptyString(obj["subtitle"] ?? obj["description"])
            let badge = LCAgentRichJSONHelpers.nonEmptyString(obj["badge"] ?? obj["tag"])

            if let rawComponents = LCAgentRichJSONHelpers.arrayValue(obj["components"] ?? obj["items"] ?? obj["blocks"] ?? obj["elements"] ?? obj["children"]),
               obj["type"] == nil {
                var parsed: [Component] = []
                parsed.reserveCapacity(min(rawComponents.count, maxComponents))
                for (idx, element) in rawComponents.enumerated() {
                    guard parsed.count < maxComponents else { break }
                    if let component = parseComponent(element, index: idx) {
                        parsed.append(component)
                    }
                }
                if !parsed.isEmpty {
                    return LCAgentGenerativeUISpec(title: title, subtitle: subtitle, badge: badge, components: parsed)
                }
            }

            // Single explicit component object at top level
            if obj["type"] != nil || obj["kind"] != nil || obj["component"] != nil,
               let single = parseComponent(rootValue, index: 0) {
                return LCAgentGenerativeUISpec(title: nil, subtitle: nil, badge: badge, components: [single])
            }

            // Top-level shorthand schema (e.g. {"title": "...", "stats": [...], "progress": [...]})
            let shorthandComponents = parseShorthandComponents(from: obj)
            if !shorthandComponents.isEmpty {
                return LCAgentGenerativeUISpec(title: title, subtitle: subtitle, badge: badge, components: shorthandComponents)
            }

            return nil

        default:
            return nil
        }
    }

    private nonisolated static func parseShorthandComponents(from obj: [String: LCJSONValue]) -> [Component] {
        var components: [Component] = []

        func appendWrapped(type: String, value: LCJSONValue?, arrayKey: String) {
            guard components.count < maxComponents, let value else { return }
            let synthetic: LCJSONValue
            switch value {
            case .array:
                synthetic = .object(["type": .string(type), arrayKey: value])
            case .object(var dict):
                if dict["type"] == nil {
                    dict["type"] = .string(type)
                }
                if type == "key_value" && dict["rows"] == nil && dict["items"] == nil && dict["pairs"] == nil && dict["entries"] == nil && dict["data"] == nil && dict["values"] == nil {
                    var payload = dict
                    payload.removeValue(forKey: "type")
                    synthetic = .object(["type": .string("key_value"), "data": .object(payload)])
                } else {
                    synthetic = .object(dict)
                }
            case .string where type == "callout":
                synthetic = .object(["type": .string("callout"), "message": value])
            default:
                return
            }
            if let component = parseComponent(synthetic, index: components.count) {
                components.append(component)
            }
        }

        appendWrapped(type: "stats", value: obj["stats"] ?? obj["metrics"] ?? obj["kpis"], arrayKey: "items")
        appendWrapped(type: "progress_rings", value: obj["progress_rings"], arrayKey: "items")
        appendWrapped(type: "progress_bars", value: obj["progress_bars"], arrayKey: "items")
        appendWrapped(type: "progress", value: obj["progress"], arrayKey: "items")
        appendWrapped(type: "checklist", value: obj["checklist"] ?? obj["steps"] ?? obj["tasks"], arrayKey: "items")
        appendWrapped(type: "key_value", value: obj["key_value"] ?? obj["specs"] ?? obj["properties"], arrayKey: "rows")

        if let tableVal = obj["table"] {
            appendWrapped(type: "table", value: tableVal, arrayKey: "rows")
        } else if let headers = obj["headers"], let rows = obj["rows"] {
            appendWrapped(
                type: "table",
                value: .object(["headers": headers, "rows": rows]),
                arrayKey: "rows"
            )
        }

        appendWrapped(type: "callout", value: obj["callout"], arrayKey: "message")
        appendWrapped(type: "timeline", value: obj["timeline"] ?? obj["events"], arrayKey: "events")
        appendWrapped(type: "badges", value: obj["badges"] ?? obj["tags"], arrayKey: "items")

        return components
    }

    private nonisolated static func parseComponent(_ value: LCJSONValue, index: Int) -> Component? {
        guard case .object(let obj) = value else { return nil }
        let rawType = (LCAgentRichJSONHelpers.stringValue(obj["type"] ?? obj["kind"] ?? obj["component"]) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")

        let sectionTitle = LCAgentRichJSONHelpers.nonEmptyString(obj["title"] ?? obj["heading"])

        switch rawType {
        case "stats", "kpi_grid", "kpi", "metrics", "stat_grid", "stat":
            let rawItems: [LCJSONValue]
            if let arr = LCAgentRichJSONHelpers.arrayValue(obj["items"] ?? obj["stats"] ?? obj["metrics"] ?? obj["cards"]) {
                rawItems = arr
            } else if obj["label"] != nil && obj["value"] != nil {
                rawItems = [value]
            } else {
                rawItems = []
            }
            var stats: [StatItem] = []
            stats.reserveCapacity(min(rawItems.count, maxItemsPerComponent))
            for (idx, item) in rawItems.enumerated() {
                guard stats.count < maxItemsPerComponent else { break }
                guard let m = LCAgentRichJSONHelpers.dictValue(item),
                      let label = LCAgentRichJSONHelpers.nonEmptyString(m["label"] ?? m["title"] ?? m["name"]),
                      let val = LCAgentRichJSONHelpers.nonEmptyString(m["value"] ?? m["metric"]) else {
                    continue
                }
                let delta = LCAgentRichJSONHelpers.nonEmptyString(m["delta"] ?? m["change"] ?? m["subtitle"])
                let trend = Trend.parse(LCAgentRichJSONHelpers.stringValue(m["trend"]) ?? inferredTrend(from: delta))
                stats.append(StatItem(
                    id: "c\(index)-stat-\(idx)",
                    label: label,
                    value: val,
                    delta: delta,
                    trend: trend,
                    icon: LCAgentRichJSONHelpers.nonEmptyString(m["icon"] ?? m["systemImage"]),
                    color: LCAgentRichJSONHelpers.nonEmptyString(m["color"] ?? m["tint"])
                ))
            }
            guard !stats.isEmpty else { return nil }
            return Component(id: "c-\(index)-stats", kind: .stats(title: sectionTitle, items: stats))

        case "progress", "progress_ring", "progress_bar", "progress_bars", "progress_rings", "meter":
            let styleStr = LCAgentRichJSONHelpers.stringValue(obj["style"] ?? obj["variant"])?.lowercased()
            let defaultRing = rawType.contains("ring") || (styleStr?.contains("ring") == true) || (styleStr?.contains("circ") == true)
            let rawItems: [LCJSONValue]
            if let arr = LCAgentRichJSONHelpers.arrayValue(obj["items"] ?? obj["bars"] ?? obj["rings"]) {
                rawItems = arr
            } else {
                rawItems = [value]
            }
            var items: [ProgressItem] = []
            items.reserveCapacity(min(rawItems.count, maxItemsPerComponent))
            for (idx, item) in rawItems.enumerated() {
                guard items.count < maxItemsPerComponent else { break }
                guard let p = LCAgentRichJSONHelpers.dictValue(item),
                      let rawVal = LCAgentRichJSONHelpers.doubleValue(p["value"] ?? p["current"] ?? p["progress"]),
                      rawVal.isFinite else {
                    continue
                }
                let label = LCAgentRichJSONHelpers.nonEmptyString(p["label"] ?? p["title"] ?? p["name"]) ?? "Progress"
                let explicitMax = LCAgentRichJSONHelpers.doubleValue(p["max"] ?? p["total"] ?? p["target"])
                let maxVal: Double
                if let explicitMax, explicitMax.isFinite, explicitMax > 0 {
                    maxVal = explicitMax
                } else {
                    maxVal = rawVal <= 1.0 && rawVal >= 0.0 ? 1.0 : 100.0
                }
                let itemStyle = LCAgentRichJSONHelpers.stringValue(p["style"] ?? p["variant"])?.lowercased()
                let isRing = itemStyle.map { $0.contains("ring") || $0.contains("circ") } ?? defaultRing
                items.append(ProgressItem(
                    id: "c\(index)-prog-\(idx)",
                    label: label,
                    value: rawVal,
                    maxValue: maxVal,
                    detail: LCAgentRichJSONHelpers.nonEmptyString(p["detail"] ?? p["subtitle"] ?? p["caption"]),
                    color: LCAgentRichJSONHelpers.nonEmptyString(p["color"] ?? p["tint"]),
                    isRing: isRing
                ))
            }
            guard !items.isEmpty else { return nil }
            return Component(id: "c-\(index)-progress", kind: .progress(title: rawItems.count > 1 ? sectionTitle : nil, items: items))

        case "checklist", "steps", "tasks", "todo":
            guard let arr = LCAgentRichJSONHelpers.arrayValue(obj["items"] ?? obj["steps"] ?? obj["tasks"] ?? obj["rows"]) else {
                return nil
            }
            var steps: [StepItem] = []
            steps.reserveCapacity(min(arr.count, maxItemsPerComponent))
            for (idx, item) in arr.enumerated() {
                guard steps.count < maxItemsPerComponent else { break }
                switch item {
                case .string(let text):
                    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    steps.append(StepItem(id: "c\(index)-step-\(idx)", title: text, detail: nil, status: .pending))
                case .object(let s):
                    guard let title = LCAgentRichJSONHelpers.nonEmptyString(s["title"] ?? s["label"] ?? s["text"] ?? s["name"]) else {
                        continue
                    }
                    let statusRaw: String?
                    if let sStr = LCAgentRichJSONHelpers.stringValue(s["status"] ?? s["state"]) {
                        statusRaw = sStr
                    } else if let doneBool = LCAgentRichJSONHelpers.boolValue(s["done"] ?? s["checked"] ?? s["completed"]) {
                        statusRaw = doneBool ? "done" : "pending"
                    } else {
                        statusRaw = "pending"
                    }
                    steps.append(StepItem(
                        id: "c\(index)-step-\(idx)",
                        title: title,
                        detail: LCAgentRichJSONHelpers.nonEmptyString(s["detail"] ?? s["subtitle"] ?? s["description"]),
                        status: StepStatus.parse(statusRaw)
                    ))
                default:
                    continue
                }
            }
            guard !steps.isEmpty else { return nil }
            return Component(id: "c-\(index)-checklist", kind: .checklist(title: sectionTitle, items: steps))

        case "key_value", "spec", "specs", "kv", "inspector", "properties", "metadata":
            var rows: [KeyValueRow] = []
            if let arr = LCAgentRichJSONHelpers.arrayValue(obj["rows"] ?? obj["items"] ?? obj["pairs"] ?? obj["entries"]) {
                for (idx, item) in arr.enumerated() {
                    guard rows.count < maxItemsPerComponent else { break }
                    guard let r = LCAgentRichJSONHelpers.dictValue(item),
                          let key = LCAgentRichJSONHelpers.nonEmptyString(r["key"] ?? r["label"] ?? r["name"]),
                          let val = LCAgentRichJSONHelpers.nonEmptyString(r["value"]) else { continue }
                    rows.append(KeyValueRow(
                        id: "c\(index)-kv-\(idx)",
                        key: key,
                        value: val,
                        badge: LCAgentRichJSONHelpers.nonEmptyString(r["badge"] ?? r["tag"]),
                        monospaced: LCAgentRichJSONHelpers.boolValue(r["monospaced"] ?? r["mono"] ?? r["code"]) ?? false
                    ))
                }
            } else if let dict = LCAgentRichJSONHelpers.dictValue(obj["data"] ?? obj["values"]) {
                for (idx, pair) in dict.sorted(by: { $0.key < $1.key }).enumerated() {
                    guard rows.count < maxItemsPerComponent else { break }
                    if let val = LCAgentRichJSONHelpers.nonEmptyString(pair.value) {
                        rows.append(KeyValueRow(id: "c\(index)-kv-\(idx)", key: pair.key, value: val, badge: nil, monospaced: false))
                    }
                }
            }
            guard !rows.isEmpty else { return nil }
            return Component(id: "c-\(index)-kv", kind: .keyValue(title: sectionTitle, rows: rows))

        case "table", "comparison", "grid", "matrix":
            let headers: [String]
            if let rawHeaders = LCAgentRichJSONHelpers.arrayValue(obj["headers"] ?? obj["columns"]) {
                headers = Array(rawHeaders.compactMap { LCAgentRichJSONHelpers.nonEmptyString($0) }.prefix(maxTableColumns))
            } else {
                headers = []
            }
            var rows: [TableRow] = []
            if let rawRows = LCAgentRichJSONHelpers.arrayValue(obj["rows"] ?? obj["data"]) {
                for (idx, item) in rawRows.enumerated() {
                    guard rows.count < maxTableRows else { break }
                    switch item {
                    case .array(let cells):
                        let strCells = cells.prefix(maxTableColumns).map { LCAgentRichJSONHelpers.stringValue($0) ?? "" }
                        if !strCells.isEmpty {
                            rows.append(TableRow(id: "c\(index)-row-\(idx)", cells: strCells, highlight: false))
                        }
                    case .object(let rObj):
                        if let cells = LCAgentRichJSONHelpers.arrayValue(rObj["cells"] ?? rObj["values"]) {
                            let strCells = cells.prefix(maxTableColumns).map { LCAgentRichJSONHelpers.stringValue($0) ?? "" }
                            if !strCells.isEmpty {
                                rows.append(TableRow(
                                    id: "c\(index)-row-\(idx)",
                                    cells: strCells,
                                    highlight: LCAgentRichJSONHelpers.boolValue(rObj["highlight"] ?? rObj["featured"]) ?? false
                                ))
                            }
                        } else if !headers.isEmpty {
                            let strCells = headers.map { header in
                                LCAgentRichJSONHelpers.stringValue(rObj[header] ?? rObj[header.lowercased()]) ?? ""
                            }
                            rows.append(TableRow(
                                id: "c\(index)-row-\(idx)",
                                cells: strCells,
                                highlight: LCAgentRichJSONHelpers.boolValue(rObj["highlight"] ?? rObj["featured"]) ?? false
                            ))
                        }
                    default:
                        break
                    }
                }
            }
            guard !headers.isEmpty || !rows.isEmpty else { return nil }
            return Component(id: "c-\(index)-table", kind: .table(title: sectionTitle, headers: headers, rows: rows))

        case "callout", "alert", "banner", "notice", "note":
            guard let message = LCAgentRichJSONHelpers.nonEmptyString(obj["message"] ?? obj["text"] ?? obj["body"] ?? obj["detail"] ?? obj["content"]) else {
                return nil
            }
            let style = CalloutStyle.parse(LCAgentRichJSONHelpers.stringValue(obj["style"] ?? obj["variant"] ?? obj["severity"] ?? obj["level"]))
            return Component(id: "c-\(index)-callout", kind: .callout(style: style, title: sectionTitle, message: message))

        case "timeline", "history", "events", "log":
            guard let rawEvents = LCAgentRichJSONHelpers.arrayValue(obj["events"] ?? obj["items"] ?? obj["entries"]) else {
                return nil
            }
            var events: [TimelineEvent] = []
            events.reserveCapacity(min(rawEvents.count, maxItemsPerComponent))
            for (idx, item) in rawEvents.enumerated() {
                guard events.count < maxItemsPerComponent else { break }
                guard let e = LCAgentRichJSONHelpers.dictValue(item),
                      let title = LCAgentRichJSONHelpers.nonEmptyString(e["title"] ?? e["label"] ?? e["event"]) else {
                    continue
                }
                events.append(TimelineEvent(
                    id: "c\(index)-ev-\(idx)",
                    time: LCAgentRichJSONHelpers.nonEmptyString(e["time"] ?? e["timestamp"] ?? e["date"]),
                    title: title,
                    detail: LCAgentRichJSONHelpers.nonEmptyString(e["detail"] ?? e["subtitle"] ?? e["description"]),
                    status: StepStatus.parse(LCAgentRichJSONHelpers.stringValue(e["status"] ?? e["state"]))
                ))
            }
            guard !events.isEmpty else { return nil }
            return Component(id: "c-\(index)-timeline", kind: .timeline(title: sectionTitle, events: events))

        case "badges", "tags", "chips", "pills":
            guard let rawItems = LCAgentRichJSONHelpers.arrayValue(obj["items"] ?? obj["badges"] ?? obj["tags"] ?? obj["values"]) else {
                return nil
            }
            var badges: [BadgeItem] = []
            badges.reserveCapacity(min(rawItems.count, maxItemsPerComponent))
            for (idx, item) in rawItems.enumerated() {
                guard badges.count < maxItemsPerComponent else { break }
                switch item {
                case .string(let s):
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    badges.append(BadgeItem(id: "c\(index)-b-\(idx)", label: trimmed, icon: nil, color: nil))
                case .object(let b):
                    guard let label = LCAgentRichJSONHelpers.nonEmptyString(b["label"] ?? b["text"] ?? b["title"] ?? b["name"]) else {
                        continue
                    }
                    badges.append(BadgeItem(
                        id: "c\(index)-b-\(idx)",
                        label: label,
                        icon: LCAgentRichJSONHelpers.nonEmptyString(b["icon"] ?? b["systemImage"]),
                        color: LCAgentRichJSONHelpers.nonEmptyString(b["color"] ?? b["tint"])
                    ))
                default:
                    continue
                }
            }
            guard !badges.isEmpty else { return nil }
            return Component(id: "c-\(index)-badges", kind: .badges(title: sectionTitle, items: badges))

        case "divider", "separator", "hr":
            return Component(id: "c-\(index)-divider", kind: .divider(label: LCAgentRichJSONHelpers.nonEmptyString(obj["label"] ?? obj["title"])))

        case "text", "markdown", "paragraph", "heading", "caption":
            guard let content = LCAgentRichJSONHelpers.nonEmptyString(obj["content"] ?? obj["text"] ?? obj["markdown"] ?? obj["body"] ?? obj["value"] ?? obj["title"]) else {
                return nil
            }
            let style = LCAgentRichJSONHelpers.nonEmptyString(obj["style"] ?? obj["variant"]) ?? (rawType == "heading" ? "headline" : (rawType == "caption" ? "caption" : nil))
            return Component(id: "c-\(index)-text", kind: .text(content: content, isMarkdown: rawType == "markdown", style: style))

        default:
            return nil
        }
    }

    private nonisolated static func inferredTrend(from delta: String?) -> String {
        guard let delta else { return "neutral" }
        let trimmed = delta.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("+") || trimmed.hasPrefix("↑") || trimmed.hasPrefix("▲") {
            return "up"
        }
        if trimmed.hasPrefix("-") || trimmed.hasPrefix("↓") || trimmed.hasPrefix("▼") {
            return "down"
        }
        return "neutral"
    }
}

// MARK: - Generative UI Block View

struct LCAgentGenerativeUIBlockView: View {
    let rawJSON: String
    let isClosed: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var toggledStepStates: [String: LCAgentGenerativeUISpec.StepStatus] = [:]

    var body: some View {
        let parsed = LCAgentGenerativeUISpec.parse(from: rawJSON)

        if let spec = parsed {
            LCAgentRichBlockCard(
                badge: spec.badge ?? "UI CARD",
                badgeIcon: "rectangle.3.group.fill",
                badgeTint: .indigo,
                title: spec.title,
                subtitle: spec.subtitle,
                rawLanguage: "json",
                rawSource: rawJSON,
                isClosed: isClosed,
                exportFilename: spec.title ?? "ui-card",
                syncImageProvider: {
                    LCAgentPNGExportHelper.renderPNG(
                        makeExportSnapshot(spec: spec),
                        width: 390,
                        colorScheme: colorScheme
                    )
                },
                previewContent: {
                    LCAgentGenerativeUIComponentsStack(
                        components: spec.components,
                        toggledStepStates: toggledStepStates,
                        isInteractive: true,
                        useSingleColumnStats: dynamicTypeSize.isAccessibilitySize,
                        onToggleStep: { step in
                            let current = toggledStepStates[step.id] ?? step.status
                            toggledStepStates[step.id] = (current == .done) ? .pending : .done
                        }
                    )
                }
            )
        } else if !isClosed {
            LCAgentRichStreamingCard(
                badge: "UI CARD",
                systemImage: "rectangle.3.group.fill",
                statusText: "Composing interactive card…",
                tint: .indigo
            )
        } else {
            LCAgentCodeBlockView(language: "ui", code: rawJSON, isClosed: isClosed)
        }
    }

    private func makeExportSnapshot(spec: LCAgentGenerativeUISpec) -> some View {
        LCAgentRichExportCard(
            title: spec.title,
            subtitle: spec.subtitle,
            badge: spec.badge ?? "UI CARD",
            badgeIcon: "rectangle.3.group.fill",
            badgeTint: .indigo
        ) {
            LCAgentGenerativeUIComponentsStack(
                components: spec.components,
                toggledStepStates: toggledStepStates,
                isInteractive: false,
                useSingleColumnStats: false,
                onToggleStep: { _ in }
            )
        }
    }
}

// MARK: - Components Renderer

private struct LCAgentGenerativeUIComponentsStack: View {
    let components: [LCAgentGenerativeUISpec.Component]
    let toggledStepStates: [String: LCAgentGenerativeUISpec.StepStatus]
    let isInteractive: Bool
    let useSingleColumnStats: Bool
    let onToggleStep: (LCAgentGenerativeUISpec.StepItem) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(components) { component in
                renderComponent(component)
            }
        }
    }

    @ViewBuilder
    private func renderComponent(_ component: LCAgentGenerativeUISpec.Component) -> some View {
        switch component.kind {
        case .stats(let title, let items):
            statsGrid(title: title, items: items)
        case .progress(let title, let items):
            progressSection(title: title, items: items)
        case .checklist(let title, let items):
            checklistSection(title: title, items: items)
        case .keyValue(let title, let rows):
            keyValueSection(title: title, rows: rows)
        case .table(let title, let headers, let rows):
            tableSection(title: title, headers: headers, rows: rows)
        case .callout(let style, let title, let message):
            calloutBanner(style: style, title: title, message: message)
        case .timeline(let title, let events):
            timelineSection(title: title, events: events)
        case .badges(let title, let items):
            badgesSection(title: title, items: items)
        case .divider(let label):
            dividerRow(label: label)
        case .text(let content, let isMarkdown, let style):
            textBlock(content: content, isMarkdown: isMarkdown, style: style)
        }
    }

    // MARK: 1. Stats / KPI Grid

    private func statsGrid(title: String?, items: [LCAgentGenerativeUISpec.StatItem]) -> some View {
        let columnCount = (useSingleColumnStats || items.count == 1) ? 1 : 2
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: columnCount)

        return VStack(alignment: .leading, spacing: 6) {
            if let title {
                sectionHeading(title)
            }

            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(items) { item in
                    let accent = LCAgentRichColorPalette.resolveColor(item.color, fallback: .accentColor)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            if let icon = item.icon, UIImage(systemName: icon) != nil {
                                Image(systemName: icon)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(accent)
                                    .accessibilityHidden(true)
                            }
                            Text(item.label)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }

                        Text(item.value)
                            .font(.headline.monospacedDigit().weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)

                        if let delta = item.delta {
                            let trendColor: Color = switch item.trend {
                            case .up: .green
                            case .down: .red
                            case .neutral: .secondary
                            }
                            let trendIcon: String? = switch item.trend {
                            case .up: "arrow.up.right"
                            case .down: "arrow.down.right"
                            case .neutral: nil
                            }
                            HStack(spacing: 3) {
                                if let trendIcon {
                                    Image(systemName: trendIcon)
                                        .font(.system(size: 9, weight: .bold))
                                }
                                Text(delta)
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(LCAgentDisplayHelpers.adaptiveBadgeForeground(for: trendColor, colorScheme: colorScheme))
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color(uiColor: .secondarySystemGroupedBackground))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(accent.opacity(item.color != nil ? 0.22 : 0.08), lineWidth: 0.75)
                    }
                }
            }
        }
    }

    // MARK: 2. Progress Rings & Bars

    private func progressSection(title: String?, items: [LCAgentGenerativeUISpec.ProgressItem]) -> some View {
        let rings = items.filter(\.isRing)
        let bars = items.filter { !$0.isRing }

        return VStack(alignment: .leading, spacing: 8) {
            if let title {
                sectionHeading(title)
            }

            if !rings.isEmpty {
                let ringColumns = Array(repeating: GridItem(.flexible(), spacing: 10), count: min(3, max(1, rings.count)))
                LazyVGrid(columns: ringColumns, spacing: 10) {
                    ForEach(rings) { item in
                        let tint = LCAgentRichColorPalette.resolveColor(item.color, fallback: .accentColor)
                        VStack(spacing: 6) {
                            ZStack {
                                Circle()
                                    .stroke(tint.opacity(0.16), lineWidth: 7)
                                Circle()
                                    .trim(from: 0, to: item.fraction)
                                    .stroke(
                                        AngularGradient(
                                            colors: [tint.opacity(0.75), tint],
                                            center: .center
                                        ),
                                        style: StrokeStyle(lineWidth: 7, lineCap: .round)
                                    )
                                    .rotationEffect(.degrees(-90))

                                Text(item.percentText)
                                    .font(.caption.monospacedDigit().weight(.bold))
                                    .foregroundStyle(.primary)
                            }
                            .frame(width: 58, height: 58)

                            Text(item.label)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)

                            if let detail = item.detail {
                                Text(detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity)
                        .background {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color(uiColor: .secondarySystemGroupedBackground))
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
                        }
                    }
                }
            }

            if !bars.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(bars) { item in
                        let tint = LCAgentRichColorPalette.resolveColor(item.color, fallback: .accentColor)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(item.label)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                Text(item.detail ?? item.percentText)
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }

                            GeometryReader { proxy in
                                let safeFraction = item.fraction.isFinite ? max(0, min(1, item.fraction)) : 0
                                let rawWidth = proxy.size.width * safeFraction
                                let fillWidth = (proxy.size.width.isFinite && rawWidth.isFinite) ? max(4, rawWidth) : 0
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(tint.opacity(0.16))
                                    Capsule()
                                        .fill(
                                            LinearGradient(
                                                colors: [tint.opacity(0.82), tint],
                                                startPoint: .leading,
                                                endPoint: .trailing
                                            )
                                        )
                                        .frame(width: safeFraction > 0 ? fillWidth : 0)
                                }
                            }
                            .frame(height: 8)
                        }
                        .padding(10)
                        .background {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color(uiColor: .secondarySystemGroupedBackground))
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
                        }
                    }
                }
            }
        }
    }

    // MARK: 3. Checklist / Steps

    private func checklistSection(title: String?, items: [LCAgentGenerativeUISpec.StepItem]) -> some View {
        let doneCount = items.filter { (toggledStepStates[$0.id] ?? $0.status) == .done }.count

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let title {
                    sectionHeading(title)
                }
                Spacer(minLength: 4)
                Text("\(doneCount)/\(items.count)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(items) { item in
                    let effectiveStatus = toggledStepStates[item.id] ?? item.status
                    let rowBody = HStack(alignment: .top, spacing: 10) {
                        stepStatusIcon(effectiveStatus)
                            .padding(.top, 1)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(effectiveStatus == .done ? .secondary : .primary)
                                .strikethrough(effectiveStatus == .done, color: .secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            if let detail = item.detail {
                                Text(detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(uiColor: .secondarySystemGroupedBackground))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
                    }

                    if isInteractive && (effectiveStatus == .done || effectiveStatus == .pending) {
                        Button {
                            onToggleStep(item)
                        } label: {
                            rowBody
                        }
                        .buttonStyle(.plain)
                    } else {
                        rowBody
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func stepStatusIcon(_ status: LCAgentGenerativeUISpec.StepStatus) -> some View {
        switch status {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(.green)
        case .inProgress:
            Image(systemName: "circle.dotted.circle.fill")
                .font(.subheadline)
                .foregroundStyle(.blue)
        case .pending:
            Image(systemName: "circle")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(.red)
        case .warning:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.subheadline)
                .foregroundStyle(.orange)
        }
    }

    // MARK: 4. Key-Value Inspector

    private func keyValueSection(title: String?, rows: [LCAgentGenerativeUISpec.KeyValueRow]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                sectionHeading(title)
            }

            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                    if idx > 0 {
                        Divider()
                            .padding(.leading, 10)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(row.key)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 72, alignment: .leading)

                        Spacer(minLength: 6)

                        Text(row.value)
                            .font(row.monospaced ? .caption.monospaced().weight(.medium) : .caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.trailing)

                        if let badge = row.badge {
                            LCAgentBadgePill(badge, tint: .accentColor)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
            }
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
            }
        }
    }

    // MARK: 5. Comparison Table

    private func tableSection(
        title: String?,
        headers: [String],
        rows: [LCAgentGenerativeUISpec.TableRow]
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                sectionHeading(title)
            }

            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    if !headers.isEmpty {
                        GridRow {
                            ForEach(Array(headers.enumerated()), id: \.offset) { colIdx, header in
                                Text(header)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .frame(minWidth: 72, maxWidth: .infinity, alignment: colIdx == 0 ? .leading : .trailing)
                            }
                        }
                        .background(Color.primary.opacity(colorScheme == .light ? 0.05 : 0.09))
                    }

                    ForEach(Array(rows.enumerated()), id: \.element.id) { rowIdx, row in
                        Divider()
                            .gridCellUnsizedAxes(.horizontal)
                        GridRow {
                            ForEach(Array(row.cells.enumerated()), id: \.offset) { colIdx, cell in
                                tableCellContent(cell, isFirstCol: colIdx == 0, isHighlightedRow: row.highlight)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .frame(minWidth: 72, maxWidth: .infinity, alignment: colIdx == 0 ? .leading : .trailing)
                            }
                        }
                        .background {
                            if row.highlight {
                                Color.accentColor.opacity(colorScheme == .light ? 0.10 : 0.16)
                            } else if rowIdx % 2 == 1 {
                                Color.primary.opacity(0.025)
                            } else {
                                Color.clear
                            }
                        }
                    }
                }
            }
            .scrollIndicators(.visible)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            }
        }
    }

    @ViewBuilder
    private func tableCellContent(_ raw: String, isFirstCol: Bool, isHighlightedRow: Bool) -> some View {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !isFirstCol, ["pass", "passed", "yes", "ok", "active", "ready", "supported", "✓"].contains(lower) {
            LCAgentBadgePill(raw, tint: .green)
        } else if !isFirstCol, ["fail", "failed", "no", "error", "blocked", "unsupported", "✗"].contains(lower) {
            LCAgentBadgePill(raw, tint: .red)
        } else if !isFirstCol, ["warn", "warning", "partial", "beta", "pending"].contains(lower) {
            LCAgentBadgePill(raw, tint: .orange)
        } else {
            Text(raw)
                .font(isFirstCol || isHighlightedRow ? .caption.weight(.semibold) : .caption)
                .foregroundStyle(.primary)
                .lineLimit(2)
        }
    }

    // MARK: 6. Callout / Alert

    private func calloutBanner(
        style: LCAgentGenerativeUISpec.CalloutStyle,
        title: String?,
        message: String
    ) -> some View {
        let fg = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: style.tint, colorScheme: colorScheme)

        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: style.icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(fg)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                if let title {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(fg)
                }
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(11)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(style.tint.opacity(colorScheme == .light ? 0.10 : 0.16))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(style.tint.opacity(0.28), lineWidth: 0.75)
        }
    }

    // MARK: 7. Timeline

    private func timelineSection(title: String?, events: [LCAgentGenerativeUISpec.TimelineEvent]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                sectionHeading(title)
            }

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(events.enumerated()), id: \.element.id) { idx, event in
                    let isLast = idx == events.count - 1
                    let dotColor: Color = switch event.status {
                    case .done: .green
                    case .inProgress: .blue
                    case .failed: .red
                    case .warning: .orange
                    case .pending: .secondary
                    }

                    HStack(alignment: .top, spacing: 10) {
                        VStack(spacing: 0) {
                            Circle()
                                .fill(dotColor)
                                .frame(width: 9, height: 9)
                                .padding(.top, 4)

                            if !isLast {
                                Rectangle()
                                    .fill(Color.primary.opacity(0.14))
                                    .frame(width: 1.5)
                                    .frame(maxHeight: .infinity)
                                    .padding(.top, 3)
                            }
                        }
                        .frame(width: 12)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(event.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 4)
                                if let time = event.time {
                                    Text(time)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let detail = event.detail {
                                Text(detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.bottom, isLast ? 2 : 12)
                    }
                }
            }
            .padding(10)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
            }
        }
    }

    // MARK: 8. Badges Flow

    private func badgesSection(title: String?, items: [LCAgentGenerativeUISpec.BadgeItem]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                sectionHeading(title)
            }

            LCAgentBadgeFlowLayout(spacing: 6) {
                ForEach(items) { item in
                    let tint = LCAgentRichColorPalette.resolveColor(item.color, fallback: .secondary)
                    let validIcon = item.icon.flatMap { UIImage(systemName: $0) != nil ? $0 : nil }
                    LCAgentBadgePill(item.label, systemImage: validIcon, tint: tint)
                }
            }
        }
    }

    // MARK: 9. Divider & Text / Markdown

    private func dividerRow(label: String?) -> some View {
        Group {
            if let label {
                HStack(spacing: 8) {
                    VStack { Divider() }
                    Text(label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    VStack { Divider() }
                }
            } else {
                Divider()
            }
        }
        .padding(.vertical, 2)
    }

    private func textBlock(content: String, isMarkdown: Bool, style: String?) -> some View {
        let font: Font = switch (style ?? "").lowercased() {
        case "title": .subheadline.weight(.bold)
        case "headline", "heading": .subheadline.weight(.semibold)
        case "caption", "footnote": .caption
        default: .callout
        }

        return Group {
            if isMarkdown, let attributed = LCAgentMarkdownRenderCache.inlineAttributedString(content) {
                Text(attributed)
            } else {
                Text(content)
            }
        }
        .font(font)
        .foregroundStyle((style ?? "").lowercased() == "caption" ? .secondary : .primary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

// MARK: - Wrapping Flow Layout for Badges

private struct LCAgentBadgeFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxUsedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += lineHeight + spacing
                lineHeight = 0
            }
            maxUsedWidth = max(maxUsedWidth, currentX + size.width)
            currentX += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: maxUsedWidth, height: currentY + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += lineHeight + spacing
                lineHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            currentX += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
