//
//  LCDebugStudioManager.swift
//  LiveContainerSwiftUI
//
//  Observable per-domain stores & localhost/LAN SSE client communicating with
//  LCDebugAgent inside the running guest app.
//

import Foundation
import Observation
import SwiftUI

// MARK: - Isolated Per-Domain Observable Stores

@MainActor
@Observable
final class LCDebugTelemetryStore {
    var pid: Int = 0
    var localPort: Int = 0
    var lanPort: Int = 0
    var isMacLANEnabled: Bool = UserDefaults.lcShared().bool(forKey: "LCDebugLANEnabled")
    var lanIP: String = ""
    var authToken: String = ""
    var cpuPercent: Double = 0
    var memoryMB: Double = 0
    var fps: Int = 0
    var threadCount: Int = 0
    var isJIT: Bool = false
    var isXRayEnabled: Bool = false
    var isTapInspectEnabled: Bool = false
    var isNotificationMonitorEnabled: Bool = false
    var networkPaused: Bool = false

    var macLANURLString: String? {
        guard isMacLANEnabled, !lanIP.isEmpty, lanPort > 0 else { return nil }
        if !authToken.isEmpty {
            return "http://\(lanIP):\(lanPort)?token=\(authToken)"
        }
        return "http://\(lanIP):\(lanPort)"
    }
}

@MainActor
@Observable
final class LCDebugConsoleStore {
    var logs: [LCDebugLogEntry] = []
    var filteredLogs: [LCDebugLogEntry] = []
    var searchQuery: String = "" {
        didSet { recomputeFilteredLogs() }
    }
    var streamFilter: LCDebugLogStreamFilter = .all {
        didSet { recomputeFilteredLogs() }
    }
    var isPaused: Bool = false {
        didSet {
            if oldValue && !isPaused {
                flushPausedBuffer()
            }
        }
    }
    var autoScroll: Bool = true
    var selectedLog: LCDebugLogEntry? = nil

    private(set) var totalCount: Int = 0
    private(set) var errorCount: Int = 0
    private(set) var pausedBufferedCount: Int = 0

    @ObservationIgnored private var pausedBuffer: [LCDebugLogEntry] = []

    func replaceAll(_ entries: [LCDebugLogEntry]) {
        pausedBuffer.removeAll(keepingCapacity: true)
        pausedBufferedCount = 0
        logs = entries
        recomputeAllDerived()
    }

    func appendBatch(_ incoming: [LCDebugLogEntry]) {
        guard !incoming.isEmpty else { return }
        if isPaused {
            pausedBuffer.append(contentsOf: incoming)
            if pausedBuffer.count > 2000 {
                pausedBuffer.removeFirst(pausedBuffer.count - 2000)
            }
            pausedBufferedCount = pausedBuffer.count
            return
        }
        logs.append(contentsOf: incoming)
        if logs.count > 2000 {
            logs.removeFirst(logs.count - 2000)
        }
        recomputeAllDerived()
    }

    private func flushPausedBuffer() {
        guard !pausedBuffer.isEmpty else {
            pausedBufferedCount = 0
            return
        }
        let buffered = pausedBuffer
        pausedBuffer.removeAll(keepingCapacity: true)
        pausedBufferedCount = 0
        logs.append(contentsOf: buffered)
        if logs.count > 2000 {
            logs.removeFirst(logs.count - 2000)
        }
        recomputeAllDerived()
    }

    func clear() {
        pausedBuffer.removeAll(keepingCapacity: true)
        pausedBufferedCount = 0
        logs.removeAll()
        recomputeAllDerived()
    }

    private func recomputeAllDerived() {
        totalCount = logs.count
        var errs = 0
        for item in logs where item.isErrorLike { errs += 1 }
        errorCount = errs
        recomputeFilteredLogs()
    }

    private func recomputeFilteredLogs() {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        filteredLogs = logs.filter { entry in
            switch streamFilter {
            case .all: break
            case .stdio:
                guard entry.stream == "stdout" || entry.stream == "stderr" else { return false }
            case .nslog:
                guard entry.stream == "nslog" else { return false }
            case .oslog:
                guard entry.stream == "oslog" else { return false }
            case .webview:
                guard entry.stream == "webview" else { return false }
            case .errors:
                guard entry.isErrorLike else { return false }
            }
            guard !q.isEmpty else { return true }
            return entry.text.localizedCaseInsensitiveContains(q)
                || entry.stream.localizedCaseInsensitiveContains(q)
                || (entry.subsystem?.localizedCaseInsensitiveContains(q) ?? false)
                || (entry.category?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }
}

@MainActor
@Observable
final class LCDebugNetworkStore {
    var transactions: [LCDebugNetworkEntry] = []
    var filteredTransactions: [LCDebugNetworkEntry] = []
    var availableHosts: [String] = []

    var searchQuery: String = "" {
        didSet { recomputeFiltered() }
    }
    var statusFilter: LCDebugNetworkStatusFilter = .all {
        didSet { recomputeFiltered() }
    }
    var typeFilter: LCDebugNetworkTypeFilter = .all {
        didSet { recomputeFiltered() }
    }
    var methodFilter: String = "ALL" {
        didSet { recomputeFiltered() }
    }
    var hostFilter: String = "ALL" {
        didSet { recomputeFiltered() }
    }

    var settings: LCDebugNetworkSettings = .default
    var selectedTransaction: LCDebugNetworkEntry? = nil
    var replayTarget: LCDebugNetworkReplayTarget? = nil
    var showSettingsSheet: Bool = false

    private(set) var totalCount: Int = 0
    private(set) var totalBytes: Int = 0
    private(set) var errorCount: Int = 0
    private(set) var inFlightCount: Int = 0
    private(set) var averageDurationMs: Int = 0

    @ObservationIgnored private var indexById: [String: Int] = [:]

    func replaceAll(_ list: [LCDebugNetworkEntry]) {
        transactions = list
        rebuildIndexById()
        recomputeAllDerived()
    }

    func applyUpserts(_ updates: [LCDebugNetworkEntry]) {
        guard !updates.isEmpty else { return }
        if indexById.count != transactions.count {
            rebuildIndexById()
        }

        var newEntries: [LCDebugNetworkEntry] = []
        var newIndexById: [String: Int] = [:]

        for tx in updates {
            if let existingIdx = indexById[tx.id], existingIdx < transactions.count {
                transactions[existingIdx] = tx
            } else if let pendingIdx = newIndexById[tx.id] {
                newEntries[pendingIdx] = tx
            } else {
                newIndexById[tx.id] = newEntries.count
                newEntries.append(tx)
            }
        }

        if !newEntries.isEmpty {
            let addedCount = newEntries.count
            let prepended = Array(newEntries.reversed())
            transactions.insert(contentsOf: prepended, at: 0)
            for idx in indexById.indices {
                indexById.values[idx] += addedCount
            }
            for (offset, tx) in prepended.enumerated() {
                indexById[tx.id] = offset
            }
        }

        let maxKeep = max(100, settings.maxTransactions)
        if transactions.count > maxKeep {
            for idx in maxKeep..<transactions.count {
                indexById.removeValue(forKey: transactions[idx].id)
            }
            transactions.removeLast(transactions.count - maxKeep)
        }

        if let currentSel = selectedTransaction,
           let selIdx = indexById[currentSel.id],
           selIdx < transactions.count {
            selectedTransaction = transactions[selIdx]
        }
        recomputeAllDerived()
    }

    func clearAll() {
        transactions.removeAll()
        indexById.removeAll(keepingCapacity: true)
        selectedTransaction = nil
        recomputeAllDerived()
    }

    func clearFilteredOnly() {
        let removeIDs = Set(filteredTransactions.map(\.id))
        transactions.removeAll { removeIDs.contains($0.id) }
        rebuildIndexById()
        if let sel = selectedTransaction, removeIDs.contains(sel.id) {
            selectedTransaction = nil
        }
        recomputeAllDerived()
    }

    private func rebuildIndexById() {
        indexById.removeAll(keepingCapacity: true)
        indexById.reserveCapacity(transactions.count)
        for (idx, item) in transactions.enumerated() {
            indexById[item.id] = idx
        }
    }

    func resetFilters() {
        searchQuery = ""
        statusFilter = .all
        typeFilter = .all
        methodFilter = "ALL"
        hostFilter = "ALL"
    }

    private func recomputeAllDerived() {
        var hosts = Set<String>()
        var bytesSum = 0
        var errSum = 0
        var liveSum = 0
        var durSum = 0
        var durCount = 0

        for tx in transactions {
            let h = tx.resolvedHost
            if !h.isEmpty { hosts.insert(h) }
            bytesSum += tx.effectiveByteCount
            if tx.isInFlight { liveSum += 1 }
            if tx.isFailure { errSum += 1 }
            if !tx.isInFlight && tx.durationMs > 0 {
                durSum += tx.durationMs
                durCount += 1
            }
        }

        totalCount = transactions.count
        availableHosts = hosts.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        totalBytes = bytesSum
        errorCount = errSum
        inFlightCount = liveSum
        averageDurationMs = durCount > 0 ? (durSum / durCount) : 0
        if hostFilter != "ALL" && !hosts.contains(hostFilter) {
            hostFilter = "ALL"
        }
        recomputeFiltered()
    }

    private func recomputeFiltered() {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        filteredTransactions = transactions.filter { tx in
            switch statusFilter {
            case .all: break
            case .inFlight:
                guard tx.isInFlight else { return false }
            case .ok2xx:
                guard (200...299).contains(tx.statusCode) else { return false }
            case .redir3xx:
                guard (300...399).contains(tx.statusCode) else { return false }
            case .errors:
                guard tx.isFailure else { return false }
            }

            switch typeFilter {
            case .all: break
            case .urlsession:
                guard tx.source == nil || tx.source == "urlsession" || tx.source == "urlconnection" else { return false }
            case .graphql:
                guard tx.isGraphQL == true else { return false }
            case .webview:
                guard tx.source == "webview" else { return false }
            case .websocket:
                guard tx.source == "websocket" else { return false }
            case .json:
                guard tx.mimeType.localizedCaseInsensitiveContains("json") else { return false }
            case .media:
                let m = tx.mimeType.lowercased()
                guard m.hasPrefix("image/") || m.hasPrefix("audio/") || m.hasPrefix("video/") else { return false }
            }

            if methodFilter != "ALL" && tx.method.uppercased() != methodFilter {
                return false
            }
            if hostFilter != "ALL" && tx.resolvedHost != hostFilter {
                return false
            }

            guard !q.isEmpty else { return true }
            return tx.url.localizedCaseInsensitiveContains(q)
                || tx.method.localizedCaseInsensitiveContains(q)
                || tx.displaySource.localizedCaseInsensitiveContains(q)
                || tx.mimeType.localizedCaseInsensitiveContains(q)
                || (tx.graphQLOperation?.localizedCaseInsensitiveContains(q) ?? false)
                || "\(tx.statusCode)".contains(q)
        }
    }
}

@MainActor
@Observable
final class LCDebugInspectorStore {
    var uiEvents: [LCDebugUIEventEntry] = []
    var filteredUIEvents: [LCDebugUIEventEntry] = []
    var eventSearch: String = "" {
        didSet { recomputeFilteredEvents() }
    }
    var eventKindFilter: LCDebugUIEventKindFilter = .all {
        didSet { recomputeFilteredEvents() }
    }
    var selectedEvent: LCDebugUIEventEntry? = nil
    private(set) var totalEventCount: Int = 0

    var hierarchyWindows: [LCDebugHierarchyWindow] = []
    var hierarchyText: String = ""
    var isLoadingHierarchy: Bool = false

    var dylibs: [LCDebugDylibEntry] = []
    var objcClasses: [String] = []
    var selectedClassDetail: LCDebugClassDetail? = nil
    var sandboxSummary: LCDebugSandboxSummary? = nil
    var fridaInfo: LCDebugFridaInfo? = nil
    var traceEvents: [LCDebugTraceEventEntry] = []
    var scriptEvents: [LCDebugScriptEventEntry] = []

    var selectedView: LCDebugSelectedView? = nil
    var inspectedViewSheetItem: LCDebugSelectedView? = nil

    func appendTraceEvents(_ incoming: [LCDebugTraceEventEntry]) {
        guard !incoming.isEmpty else { return }
        traceEvents.append(contentsOf: incoming)
        if traceEvents.count > 250 {
            traceEvents.removeFirst(traceEvents.count - 250)
        }
    }

    func replaceTraceEvents(_ list: [LCDebugTraceEventEntry]) {
        traceEvents = list
    }

    func appendScriptEvents(_ incoming: [LCDebugScriptEventEntry]) {
        guard !incoming.isEmpty else { return }
        scriptEvents.append(contentsOf: incoming)
        if scriptEvents.count > 250 {
            scriptEvents.removeFirst(scriptEvents.count - 250)
        }
    }

    func replaceScriptEvents(_ list: [LCDebugScriptEventEntry]) {
        if list.count > 250 {
            scriptEvents = Array(list.suffix(250))
        } else {
            scriptEvents = list
        }
    }

    func clearScriptEvents() {
        scriptEvents.removeAll()
    }

    func replaceEvents(_ list: [LCDebugUIEventEntry]) {
        uiEvents = list
        recomputeFilteredEvents()
    }

    func prependEvents(_ incoming: [LCDebugUIEventEntry]) {
        guard !incoming.isEmpty else { return }
        uiEvents.insert(contentsOf: incoming.reversed(), at: 0)
        if uiEvents.count > 500 {
            uiEvents.removeLast(uiEvents.count - 500)
        }
        recomputeFilteredEvents()
    }

    func clearEvents() {
        uiEvents.removeAll()
        recomputeFilteredEvents()
    }

    private func recomputeFilteredEvents() {
        totalEventCount = uiEvents.count
        let q = eventSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        filteredUIEvents = uiEvents.filter { ev in
            if eventKindFilter != .all && ev.kind.lowercased() != eventKindFilter.rawValue.lowercased() {
                if !(eventKindFilter == .notification && ev.kind.lowercased() == "notification") {
                    return false
                }
            }
            guard !q.isEmpty else { return true }
            return ev.title.localizedCaseInsensitiveContains(q)
                || ev.detail.localizedCaseInsensitiveContains(q)
                || ev.kind.localizedCaseInsensitiveContains(q)
                || ev.viewController.localizedCaseInsensitiveContains(q)
        }
    }
}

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

// MARK: - Main Connection & Coordination Controller

private struct LCDebugSessionFilePayload: Decodable, Sendable {
    let pid: Int
    let localPort: Int
    let authToken: String?
}

private enum LCDecodedSSEMessage: Sendable {
    case telemetry(LCDebugStatusSnapshot)
    case log(LCDebugLogEntry)
    case network(LCDebugNetworkEntry)
    case uiEvent(LCDebugUIEventEntry)
    case tap(LCDebugSelectedView)
    case trace(LCDebugTraceEventEntry)
    case script(LCDebugScriptEventEntry)
}

private struct LCDebugDriveRequestPayload: Encodable, Sendable {
    let steps: [LCDebugDriveStep]
}

private actor LCSSEBatchBuffer {
    private var pending: [LCDecodedSSEMessage] = []
    private var flushTask: Task<Void, Never>?
    private let onFlush: @Sendable ([LCDecodedSSEMessage]) async -> Void

    init(onFlush: @escaping @Sendable ([LCDecodedSSEMessage]) async -> Void) {
        self.onFlush = onFlush
        self.pending.reserveCapacity(32)
    }

    func append(_ message: LCDecodedSSEMessage) async {
        pending.append(message)
        let shouldFlushImmediately: Bool
        switch message {
        case .telemetry, .tap:
            shouldFlushImmediately = true
        default:
            shouldFlushImmediately = pending.count >= 16
        }

        if shouldFlushImmediately {
            await flushNow()
        } else if flushTask == nil {
            flushTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
                await self?.flushFromTimer()
            }
        }
    }

    private func flushFromTimer() async {
        flushTask = nil
        await flushNow()
    }

    func flushNow() async {
        flushTask?.cancel()
        flushTask = nil
        guard !pending.isEmpty else { return }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        await onFlush(batch)
    }

    func cancel() {
        flushTask?.cancel()
        flushTask = nil
        pending.removeAll()
    }
}

private final class LCSSEDataTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let onConnected: @Sendable () -> Void

    init(
        continuation: AsyncThrowingStream<Data, Error>.Continuation,
        onConnected: @escaping @Sendable () -> Void
    ) {
        self.continuation = continuation
        self.onConnected = onConnected
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            completionHandler(.cancel)
            continuation.finish(throwing: LCDebugClientError.httpStatus(http.statusCode, nil))
            return
        }
        onConnected()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if !data.isEmpty {
            continuation.yield(data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
    }
}

@MainActor
@Observable
final class LCDebugStudioManager {
    var telemetryStore = LCDebugTelemetryStore()
    var consoleStore = LCDebugConsoleStore()
    var networkStore = LCDebugNetworkStore()
    var inspectorStore = LCDebugInspectorStore()

    var isConnected: Bool = false
    var isConnecting: Bool = false
    var connectionError: String? = nil
    var jitStatusBanner: String? = nil

    @ObservationIgnored private var expectedPID: Int32 = 0
    @ObservationIgnored private var guestTerminated: Bool = false
    @ObservationIgnored private var consecutiveReconnectFailures: Int = 0
    @ObservationIgnored private var lastStatusSelectedView: LCDebugSelectedView? = nil
    @ObservationIgnored private nonisolated(unsafe) var connectionTask: Task<Void, Never>? = nil
    @ObservationIgnored private nonisolated(unsafe) var sseTask: Task<Void, Never>? = nil
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let decoder = JSONDecoder()
    @ObservationIgnored private let encoder = JSONEncoder()

    private static let defaultRequestTimeout: TimeInterval = 12
    private static let extendedRequestTimeout: TimeInterval = 35

    private static let strictQueryValueAllowed: CharacterSet = {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-._~")
        return cs
    }()

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Self.extendedRequestTimeout
        config.timeoutIntervalForResource = 0
        self.session = URLSession(configuration: config)
    }

    private var baseURL: URL? {
        guard telemetryStore.localPort > 0 else { return nil }
        return URL(string: "http://127.0.0.1:\(telemetryStore.localPort)")
    }

    deinit {
        connectionTask?.cancel()
        sseTask?.cancel()
        session.invalidateAndCancel()
    }

    static func clearStaleSessionMetadata(forPID pid: Int32 = 0) {
        if let shared = UserDefaults.lcShared() {
            if pid <= 0 {
                shared.removeObject(forKey: "LCDebugActiveSession")
                shared.removeObject(forKey: "LCDebugPendingBundleID")
                shared.removeObject(forKey: "LCDebugPendingRelativePath")
            } else if let info = shared.dictionary(forKey: "LCDebugActiveSession"),
                      let storedPID = (info["pid"] as? NSNumber)?.intValue,
                      storedPID == Int(pid) {
                shared.removeObject(forKey: "LCDebugActiveSession")
                shared.removeObject(forKey: "LCDebugPendingBundleID")
                shared.removeObject(forKey: "LCDebugPendingRelativePath")
            }
        }
        if pid > 0, let fileURL = sessionFileURL(forPID: Int(pid)) {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    private static func sessionFileURL(forPID pid: Int) -> URL? {
        guard pid > 0, let groupURL = LCSharedUtils.appGroupPath() else { return nil }
        return groupURL
            .appendingPathComponent("Library/Caches/LCDebugSessions", isDirectory: true)
            .appendingPathComponent("pid-\(pid).json")
    }

    private func discoverSession(expectedPID: Int32) -> (pid: Int, port: Int, token: String)? {
        if expectedPID > 0,
           let fileURL = Self.sessionFileURL(forPID: Int(expectedPID)),
           let data = try? Data(contentsOf: fileURL),
           let payload = try? decoder.decode(LCDebugSessionFilePayload.self, from: data),
           payload.pid == Int(expectedPID),
           payload.localPort > 0 {
            return (payload.pid, payload.localPort, payload.authToken ?? "")
        }

        if let info = UserDefaults.lcShared().dictionary(forKey: "LCDebugActiveSession"),
           let port = info["localPort"] as? Int, port > 0 {
            let sessionPID = info["pid"] as? Int ?? 0
            let token = info["authToken"] as? String ?? ""
            if expectedPID > 0 {
                if sessionPID == Int(expectedPID) {
                    return (sessionPID, port, token)
                }
            } else if sessionPID > 0 {
                return (sessionPID, port, token)
            }
        }
        return nil
    }

    func startConnecting(expectedPID: Int32) {
        disconnect(clearPersistedSession: false)
        self.expectedPID = expectedPID
        self.guestTerminated = false
        self.consecutiveReconnectFailures = 0
        self.connectionError = nil
        self.isConnecting = true
        self.telemetryStore.localPort = 0
        if expectedPID > 0 {
            telemetryStore.pid = Int(expectedPID)
        }

        connectionTask = Task { [weak self] in
            let deadline = Date().addingTimeInterval(25)
            while !Task.isCancelled && Date() < deadline {
                guard let self, !self.guestTerminated else { return }
                if expectedPID > 0 && self.isProcessDead(expectedPID) {
                    self.stopForDeadGuest(message: "Guest process (PID \(expectedPID)) exited.")
                    return
                }
                if let discovered = self.discoverSession(expectedPID: expectedPID) {
                    self.telemetryStore.localPort = discovered.port
                    self.telemetryStore.pid = discovered.pid
                    if !discovered.token.isEmpty {
                        self.telemetryStore.authToken = discovered.token
                    }
                    if await self.bootstrapConnection() {
                        self.isConnecting = false
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard let self, !Task.isCancelled, !self.isConnected, !self.guestTerminated else { return }
            self.isConnecting = false
            self.connectionError = "Timed out connecting to Debug Agent (PID \(expectedPID)). Tap Retry to reconnect."
        }
    }

    func reconnect() {
        startConnecting(expectedPID: expectedPID)
    }

    @MainActor
    func waitWhileConnecting(timeoutSeconds: Double = 6.0) async -> Bool {
        if isConnected {
            return true
        }
        guard isConnecting else {
            return false
        }
        let deadline = Date().addingTimeInterval(max(0, timeoutSeconds))
        while Date() < deadline {
            if isConnected {
                return true
            }
            if !isConnecting || connectionError != nil || guestTerminated {
                return false
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return isConnected
    }

    func markGuestExited(pid: Int32? = nil) {
        guestTerminated = true
        let targetPID = pid ?? (expectedPID > 0 ? expectedPID : Int32(telemetryStore.pid))
        stopForDeadGuest(
            message: targetPID > 0 ? "Guest process (PID \(targetPID)) exited." : "Guest process exited."
        )
        Self.clearStaleSessionMetadata(forPID: targetPID)
    }

    func disconnect(clearPersistedSession: Bool = true) {
        connectionTask?.cancel()
        connectionTask = nil
        sseTask?.cancel()
        sseTask = nil
        isConnected = false
        isConnecting = false
        consecutiveReconnectFailures = 0
        if clearPersistedSession {
            let pidToClear = expectedPID > 0 ? expectedPID : Int32(telemetryStore.pid)
            telemetryStore.localPort = 0
            Self.clearStaleSessionMetadata(forPID: pidToClear)
        }
    }

    private func stopForDeadGuest(message: String) {
        connectionTask?.cancel()
        connectionTask = nil
        sseTask?.cancel()
        sseTask = nil
        isConnected = false
        isConnecting = false
        telemetryStore.localPort = 0
        connectionError = message
    }

    private func isProcessDead(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        errno = 0
        if kill(pid, 0) != 0 && errno == ESRCH {
            return true
        }
        errno = 0
        if getpgid(pid) < 0 && errno == ESRCH {
            return true
        }
        return false
    }

    private func bootstrapConnection() async -> Bool {
        guard let base = baseURL else { return false }
        guard let status: LCDebugStatusSnapshot = await fetchJSON(url: base.appendingPathComponent("api/status")) else {
            return false
        }
        if expectedPID > 0, let actualPID = status.pid, actualPID != Int(expectedPID) {
            return false
        }
        apply(status: status)
        isConnected = true
        connectionError = nil
        await fetchInitialCollections(base: base)
        await loadNetworkSettings()
        startSSEStream()
        return true
    }

    func refreshStatusAndSnapshots() async {
        guard let base = baseURL else { return }
        if let status: LCDebugStatusSnapshot = await fetchJSON(url: base.appendingPathComponent("api/status")) {
            apply(status: status)
            isConnected = true
            connectionError = nil
        }
        await fetchInitialCollections(base: base)
    }

    private func fetchInitialCollections(base: URL) async {
        async let logsFetch: [LCDebugLogEntry]? = fetchJSON(url: base.appendingPathComponent("api/logs"))
        async let netFetch: [LCDebugNetworkEntry]? = fetchJSON(url: base.appendingPathComponent("api/network"))
        async let evFetch: [LCDebugUIEventEntry]? = fetchJSON(url: base.appendingPathComponent("api/events"))

        if let initialLogs = await logsFetch {
            consoleStore.replaceAll(initialLogs)
        }
        if let initialNet = await netFetch {
            networkStore.replaceAll(initialNet)
        }
        if let initialEvents = await evFetch {
            inspectorStore.replaceEvents(initialEvents)
        }
    }

    private nonisolated static func makeSSEChunkStream(
        session: URLSession,
        request: URLRequest,
        onConnected: @escaping @Sendable () -> Void
    ) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let delegate = LCSSEDataTaskDelegate(continuation: continuation, onConnected: onConnected)
            let task = session.dataTask(with: request)
            task.delegate = delegate
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
            task.resume()
        }
    }

    private func startSSEStream() {
        sseTask?.cancel()
        let session = self.session

        sseTask = Task.detached(priority: .utility) { [weak self] in
            let bgDecoder = JSONDecoder()
            var retryAttempt = 0

            while !Task.isCancelled {
                guard let req = await self?.makeStreamRequest() else {
                    break
                }

                let batchBuffer = LCSSEBatchBuffer { [weak self] batch in
                    await MainActor.run { [weak self] in
                        self?.applySSEBatch(batch)
                    }
                }

                var receivedConnected = false
                do {
                    let stream = Self.makeSSEChunkStream(session: session, request: req) { [weak self] in
                        Task { @MainActor [weak self] in
                            self?.isConnected = true
                            self?.connectionError = nil
                            self?.consecutiveReconnectFailures = 0
                        }
                    }

                    var currentEvent = "message"
                    var dataLines: [String] = []
                    var lineBuffer = Data()
                    lineBuffer.reserveCapacity(1024)

                    func handleDecodedLine(_ line: String) async {
                        if line.isEmpty {
                            if !dataLines.isEmpty {
                                let joined = dataLines.joined(separator: "\n")
                                if let decoded = Self.decodeSSEEvent(name: currentEvent, jsonString: joined, decoder: bgDecoder) {
                                    await batchBuffer.append(decoded)
                                }
                            }
                            currentEvent = "message"
                            dataLines.removeAll(keepingCapacity: true)
                        } else if line.hasPrefix(":") {
                            // SSE comment / keepalive
                        } else if line.hasPrefix("event:") {
                            currentEvent = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                        } else if line.hasPrefix("data:") {
                            var payload = String(line.dropFirst(5))
                            if payload.hasPrefix(" ") {
                                payload.removeFirst()
                            }
                            dataLines.append(payload)
                        }
                    }

                    for try await chunk in stream {
                        if Task.isCancelled { break }
                        if !receivedConnected {
                            receivedConnected = true
                            retryAttempt = 0
                        }

                        var sliceStart = chunk.startIndex
                        while let lfIndex = chunk[sliceStart...].firstIndex(of: 0x0A) {
                            if lineBuffer.isEmpty {
                                var lineSlice = chunk[sliceStart..<lfIndex]
                                if lineSlice.last == 0x0D {
                                    lineSlice = lineSlice.dropLast()
                                }
                                await handleDecodedLine(String(decoding: lineSlice, as: UTF8.self))
                            } else {
                                lineBuffer.append(contentsOf: chunk[sliceStart..<lfIndex])
                                if lineBuffer.last == 0x0D {
                                    lineBuffer.removeLast()
                                }
                                let line = String(decoding: lineBuffer, as: UTF8.self)
                                lineBuffer.removeAll(keepingCapacity: true)
                                await handleDecodedLine(line)
                            }
                            sliceStart = chunk.index(after: lfIndex)
                        }
                        if sliceStart < chunk.endIndex {
                            lineBuffer.append(contentsOf: chunk[sliceStart..<chunk.endIndex])
                        }
                    }

                    // Handle any final trailing event if the stream closed cleanly after a non-empty line
                    if !lineBuffer.isEmpty {
                        if lineBuffer.last == 0x0D {
                            lineBuffer.removeLast()
                        }
                        await handleDecodedLine(String(decoding: lineBuffer, as: UTF8.self))
                        lineBuffer.removeAll(keepingCapacity: true)
                    }
                    if !dataLines.isEmpty {
                        await handleDecodedLine("")
                    }
                    await batchBuffer.flushNow()

                    if !Task.isCancelled {
                        await MainActor.run { [weak self] in
                            guard let self, !self.guestTerminated else { return }
                            self.isConnected = false
                            self.connectionError = "Live stream closed. Reconnecting…"
                        }
                    }
                } catch {
                    await batchBuffer.cancel()
                    if Task.isCancelled { break }
                    await MainActor.run { [weak self] in
                        guard let self, !self.guestTerminated else { return }
                        self.isConnected = false
                        self.connectionError = "Live stream disconnected. Reconnecting…"
                    }
                }

                await batchBuffer.cancel()
                if Task.isCancelled { break }

                retryAttempt += 1
                let delaySeconds = min(retryAttempt, 4)
                try? await Task.sleep(for: .seconds(delaySeconds))
                if Task.isCancelled { break }

                let stillAlive = await self?.refreshForReconnect() ?? false
                if !stillAlive {
                    break
                }
            }
        }
    }

    private func makeStreamRequest() -> URLRequest? {
        guard !guestTerminated, let base = baseURL else { return nil }
        var req = authorizedRequest(url: base.appendingPathComponent("api/stream"))
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.timeoutInterval = 3600
        return req
    }

    private func refreshForReconnect() async -> Bool {
        if guestTerminated {
            stopForDeadGuest(message: "Guest process exited.")
            return false
        }

        let targetPID = expectedPID > 0 ? expectedPID : Int32(telemetryStore.pid)
        if isProcessDead(targetPID) {
            stopForDeadGuest(message: "Guest process (PID \(targetPID)) exited.")
            return false
        }

        if let discovered = discoverSession(expectedPID: targetPID) {
            if discovered.port > 0 {
                telemetryStore.localPort = discovered.port
            }
            if !discovered.token.isEmpty {
                telemetryStore.authToken = discovered.token
            }
        }

        guard let base = baseURL else {
            stopForDeadGuest(message: "Debug session closed.")
            return false
        }

        if let status: LCDebugStatusSnapshot = await fetchJSON(url: base.appendingPathComponent("api/status")) {
            if targetPID > 0, let actualPID = status.pid, actualPID != Int(targetPID) {
                stopForDeadGuest(message: "Guest process (PID \(targetPID)) exited.")
                return false
            }
            consecutiveReconnectFailures = 0
            apply(status: status)
            isConnected = true
            connectionError = nil
            await fetchInitialCollections(base: base)
            return baseURL != nil && !guestTerminated
        }

        consecutiveReconnectFailures += 1
        if guestTerminated || isProcessDead(targetPID) {
            stopForDeadGuest(
                message: targetPID > 0 ? "Guest process (PID \(targetPID)) exited." : "Guest process exited."
            )
            return false
        }

        if consecutiveReconnectFailures >= 5 {
            stopForDeadGuest(
                message: targetPID > 0
                    ? "Guest process (PID \(targetPID)) is no longer reachable. Tap Retry to reconnect."
                    : "Debug Agent is no longer reachable. Tap Retry to reconnect."
            )
            return false
        }

        return baseURL != nil && !guestTerminated
    }

    private nonisolated static func decodeSSEEvent(name: String, jsonString: String, decoder: JSONDecoder) -> LCDecodedSSEMessage? {
        guard let data = jsonString.data(using: .utf8) else { return nil }
        switch name {
        case "telemetry":
            return (try? decoder.decode(LCDebugStatusSnapshot.self, from: data)).map(LCDecodedSSEMessage.telemetry)
        case "log":
            return (try? decoder.decode(LCDebugLogEntry.self, from: data)).map(LCDecodedSSEMessage.log)
        case "network":
            return (try? decoder.decode(LCDebugNetworkEntry.self, from: data)).map(LCDecodedSSEMessage.network)
        case "uievent":
            return (try? decoder.decode(LCDebugUIEventEntry.self, from: data)).map(LCDecodedSSEMessage.uiEvent)
        case "tap":
            return (try? decoder.decode(LCDebugSelectedView.self, from: data)).map(LCDecodedSSEMessage.tap)
        case "trace":
            return (try? decoder.decode(LCDebugTraceEventEntry.self, from: data)).map(LCDecodedSSEMessage.trace)
        case "script":
            if let decoded = try? decoder.decode(LCDebugScriptEventEntry.self, from: data) {
                return .script(decoded)
            }
            return .script(LCDebugScriptEventEntry(message: jsonString))
        default:
            return nil
        }
    }

    private func applySSEBatch(_ batch: [LCDecodedSSEMessage]) {
        var newLogs: [LCDebugLogEntry] = []
        var newNets: [LCDebugNetworkEntry] = []
        var newEvents: [LCDebugUIEventEntry] = []
        var newTraces: [LCDebugTraceEventEntry] = []
        var newScriptEvents: [LCDebugScriptEventEntry] = []

        for msg in batch {
            switch msg {
            case .telemetry(let status):
                apply(status: status)
            case .log(let entry):
                newLogs.append(entry)
            case .network(let entry):
                newNets.append(entry)
            case .uiEvent(let entry):
                newEvents.append(entry)
            case .tap(let view):
                lastStatusSelectedView = view
                inspectorStore.selectedView = view
            case .trace(let traceEvent):
                newTraces.append(traceEvent)
            case .script(let scriptEvent):
                newScriptEvents.append(scriptEvent)
            }
        }

        consoleStore.appendBatch(newLogs)
        networkStore.applyUpserts(newNets)
        inspectorStore.prependEvents(newEvents)
        inspectorStore.appendTraceEvents(newTraces)
        inspectorStore.appendScriptEvents(newScriptEvents)
    }

    private func apply(status: LCDebugStatusSnapshot) {
        if let p = status.pid { telemetryStore.pid = p }
        if let lp = status.localPort { telemetryStore.localPort = lp }
        if let lanP = status.lanPort { telemetryStore.lanPort = lanP }
        if let lanEn = status.lanEnabled { telemetryStore.isMacLANEnabled = lanEn }
        if let ip = status.lanIP { telemetryStore.lanIP = ip }
        if let token = status.authToken, !token.isEmpty { telemetryStore.authToken = token }
        if let cpu = status.cpuPercent { telemetryStore.cpuPercent = cpu }
        if let mem = status.memoryMB { telemetryStore.memoryMB = mem }
        if let f = status.fps { telemetryStore.fps = f }
        if let tc = status.threadCount { telemetryStore.threadCount = tc }
        if let jit = status.isJIT { telemetryStore.isJIT = jit }
        if let xr = status.xrayEnabled { telemetryStore.isXRayEnabled = xr }
        if let ti = status.tapInspectEnabled { telemetryStore.isTapInspectEnabled = ti }
        if let nm = status.notificationMonitorEnabled { telemetryStore.isNotificationMonitorEnabled = nm }
        if let np = status.networkPaused {
            if telemetryStore.networkPaused != np {
                telemetryStore.networkPaused = np
            }
            if networkStore.settings.paused != np {
                networkStore.settings.paused = np
            }
        }
        if let nr = status.networkRedactSensitive, networkStore.settings.redactSensitive != nr {
            networkStore.settings.redactSensitive = nr
        }
        if let sv = status.selectedView, sv != lastStatusSelectedView {
            lastStatusSelectedView = sv
            inspectorStore.selectedView = sv
        }
    }

    // MARK: - Actions & Introspection API

    func setMacLAN(enabled: Bool) async {
        telemetryStore.isMacLANEnabled = enabled
        UserDefaults.lcShared().set(enabled, forKey: "LCDebugLANEnabled")
        await postAction(["action": "set_lan", "enabled": enabled])
        await refreshStatusOnly()
    }

    func toggleXRay() async {
        await postAction(["action": "toggle_xray"])
        await refreshStatusOnly()
    }

    func toggleTapInspect() async {
        await postAction(["action": "toggle_tap_inspect"])
        await refreshStatusOnly()
    }

    func toggleNotificationMonitor() async {
        await postAction(["action": "toggle_notifications"])
        await refreshStatusOnly()
    }

    func simulateMemoryWarning() async {
        await postAction(["action": "memory_warning"])
    }

    func clearLogs() async {
        consoleStore.clear()
        await postAction(["action": "clear_logs"])
    }

    func clearNetwork(filteredOnly: Bool = false) async {
        if filteredOnly {
            networkStore.clearFilteredOnly()
        } else {
            networkStore.clearAll()
            await postAction(["action": "clear_network"])
        }
    }

    func clearUIEvents() async {
        inspectorStore.clearEvents()
        await postAction(["action": "clear_events"])
    }

    func refreshStatusOnly() async {
        guard let base = baseURL else { return }
        if let status: LCDebugStatusSnapshot = await fetchJSON(url: base.appendingPathComponent("api/status")) {
            apply(status: status)
        }
    }

    func setNetworkPaused(_ paused: Bool) async {
        telemetryStore.networkPaused = paused
        networkStore.settings.paused = paused
        await postAction(["action": "set_network_paused", "paused": paused])
        await refreshStatusOnly()
    }

    func setNetworkRedactSensitive(_ redact: Bool) async {
        networkStore.settings.redactSensitive = redact
        await postAction([
            "action": "set_network_settings",
            "redactSensitive": redact,
            "redactExports": redact
        ])
        await refreshStatusOnly()
    }

    func loadNetworkSettings() async {
        guard let base = baseURL else { return }
        if let cfg: LCDebugNetworkSettings = await fetchJSON(url: base.appendingPathComponent("api/network/settings")) {
            networkStore.settings = cfg
            telemetryStore.networkPaused = cfg.paused
        }
    }

    func updateNetworkSettings(_ settings: LCDebugNetworkSettings) async {
        networkStore.settings = settings
        telemetryStore.networkPaused = settings.paused
        let dict: [String: Any] = [
            "action": "set_network_settings",
            "paused": settings.paused,
            "cacheMediaBodies": settings.cacheMediaBodies,
            "cacheLimitMB": settings.cacheLimitMB,
            "maxTransactions": settings.maxTransactions,
            "redactSensitive": settings.redactSensitive,
            "redactExports": settings.redactSensitive,
            "excludedHosts": settings.excludedHosts
        ]
        await postAction(dict)
        await loadNetworkSettings()
    }

    func excludeHost(_ host: String) async {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return }
        await postAction(["action": "exclude_host", "host": trimmed])
        await loadNetworkSettings()
    }

    func removeExcludedHost(_ host: String) async {
        await postAction(["action": "remove_excluded_host", "host": host])
        await loadNetworkSettings()
    }

    func clearExcludedHosts() async {
        await postAction(["action": "clear_excluded_hosts"])
        await loadNetworkSettings()
    }

    func fetchNetworkBody(id: String, part: String, redact: Bool) async -> LCDebugNetworkBodyPayload? {
        guard let base = baseURL else { return nil }
        var comp = URLComponents(url: base.appendingPathComponent("api/network/body"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "part", value: part),
            URLQueryItem(name: "redact", value: redact ? "1" : "0")
        ]
        guard let url = comp?.url else { return nil }
        return await fetchJSON(url: url)
    }

    private static func ensureExportsDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LCExports", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func exportHARFileURL(redact: Bool) async -> URL? {
        guard let base = baseURL else { return nil }
        var comp = URLComponents(url: base.appendingPathComponent("api/network/har"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [URLQueryItem(name: "redact", value: redact ? "1" : "0")]
        guard let url = comp?.url else { return nil }
        do {
            let (data, response) = try await session.data(for: authorizedRequest(url: url))
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            let outURL = try Self.ensureExportsDirectory()
                .appendingPathComponent("LiveContainer-Network-\(Int(Date().timeIntervalSince1970)).har")
            try data.write(to: outURL, options: .atomic)
            return outURL
        } catch {
            return nil
        }
    }

    func exportLogsFileURL() -> URL? {
        let content = consoleStore.filteredLogs.map { entry in
            let stamp = LCDebugFormatting.formatTimestamp(entry.timestamp)
            let sub = (entry.subsystem?.isEmpty == false) ? ":\(entry.subsystem!)" : ""
            return "\(stamp.isEmpty ? "" : "[\(stamp)] ")[\(entry.stream.uppercased())\(sub)] \(entry.text)"
        }.joined(separator: "\n")
        guard let data = content.data(using: .utf8) else { return nil }
        do {
            let outURL = try Self.ensureExportsDirectory()
                .appendingPathComponent("LiveContainer-Logs-\(Int(Date().timeIntervalSince1970)).log")
            try data.write(to: outURL, options: .atomic)
            return outURL
        } catch {
            return nil
        }
    }

    func replayTransaction(_ target: LCDebugNetworkReplayTarget) async -> LCDebugNetworkReplayResult {
        guard let base = baseURL else {
            return LCDebugNetworkReplayResult(ok: false, statusCode: nil, durationMs: nil, bytes: nil, error: "Not connected")
        }
        var payload: [String: Any] = [
            "method": target.method,
            "url": target.url,
            "headers": target.headers
        ]
        if let txId = target.transactionId {
            payload["transactionId"] = txId
        }
        if !target.body.isEmpty {
            payload["body"] = target.body
        }
        var req = authorizedRequest(
            url: base.appendingPathComponent("api/network/replay"),
            method: "POST",
            contentType: "application/json"
        )
        req.timeoutInterval = 35
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        do {
            let (data, _) = try await session.data(for: req)
            return try decoder.decode(LCDebugNetworkReplayResult.self, from: data)
        } catch {
            return LCDebugNetworkReplayResult(ok: false, statusCode: nil, durationMs: nil, bytes: nil, error: error.localizedDescription)
        }
    }

    func openReplayComposer(for entry: LCDebugNetworkEntry) {
        Task {
            var initialBody = entry.requestBodyPreview
            if entry.hasRequestBody == true {
                if let full = await fetchNetworkBody(id: entry.id, part: "request", redact: false), !full.text.isEmpty {
                    initialBody = full.text
                }
            }
            networkStore.replayTarget = LCDebugNetworkReplayTarget(
                id: UUID().uuidString,
                transactionId: entry.id,
                method: entry.method,
                url: entry.url,
                headers: entry.requestHeaders,
                body: initialBody
            )
        }
    }

    func loadEvents() async {
        guard let base = baseURL else { return }
        if let list: [LCDebugUIEventEntry] = await fetchJSON(url: base.appendingPathComponent("api/events")) {
            inspectorStore.replaceEvents(list)
        }
    }

    func loadHierarchy() async {
        guard let base = baseURL else { return }
        inspectorStore.isLoadingHierarchy = true
        defer { inspectorStore.isLoadingHierarchy = false }
        do {
            let (data, _) = try await session.data(for: authorizedRequest(url: base.appendingPathComponent("api/hierarchy")))
            let parsed = await Task.detached(priority: .userInitiated) {
                LCDebugFormatting.parseHierarchyWindows(from: data)
            }.value
            inspectorStore.hierarchyWindows = parsed.windows
            inspectorStore.hierarchyText = parsed.prettyJSON
        } catch {
            inspectorStore.hierarchyText = "Failed to capture view hierarchy: \(error.localizedDescription)"
        }
    }

    func loadDylibs() async {
        guard let base = baseURL else { return }
        if let list: [LCDebugDylibEntry] = await fetchJSON(url: base.appendingPathComponent("api/dylibs")) {
            inspectorStore.dylibs = list
        }
    }

    func fetchDylibsRich() async throws -> [LCDebugDylibRichEntry] {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let req = authorizedRequest(url: base.appendingPathComponent("api/dylibs"), method: "GET")
        return try await sendAndDecode(request: req, as: [LCDebugDylibRichEntry].self)
    }

    @discardableResult
    func searchObjCClasses(query: String, image: String? = nil, limit: Int? = nil) async -> [String] {
        guard let base = baseURL else { return [] }
        var comp = URLComponents(url: base.appendingPathComponent("api/classes"), resolvingAgainstBaseURL: false)
        var items: [URLQueryItem] = [URLQueryItem(name: "q", value: query)]
        if let image, !image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "image", value: image))
        }
        if let limit, limit > 0 {
            items.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        comp?.queryItems = items
        guard let url = comp?.url else { return [] }
        if let matches: [String] = await fetchJSON(url: url) {
            inspectorStore.objcClasses = matches
            return matches
        }
        return []
    }

    @discardableResult
    func inspectObjCClass(_ className: String) async -> LCDebugClassDetail? {
        guard let base = baseURL else { return nil }
        var comp = URLComponents(url: base.appendingPathComponent("api/classes"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [URLQueryItem(name: "class", value: className)]
        guard let url = comp?.url else { return nil }
        if let detail: LCDebugClassDetail = await fetchJSON(url: url) {
            inspectorStore.selectedClassDetail = detail
            return detail
        }
        return nil
    }

    func fetchObjCClassDetailRich(_ className: String) async throws -> LCDebugRichClassDetail {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/classes"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [URLQueryItem(name: "class", value: className)]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET")
        return try await sendAndDecode(request: req, as: LCDebugRichClassDetail.self)
    }

    func loadSandbox() async {
        guard let base = baseURL else { return }
        if let summary: LCDebugSandboxSummary = await fetchJSON(url: base.appendingPathComponent("api/sandbox")) {
            inspectorStore.sandboxSummary = summary
        }
    }

    func loadFridaInfo() async {
        guard let base = baseURL else { return }
        if let info: LCDebugFridaInfo = await fetchJSON(url: base.appendingPathComponent("api/frida")) {
            inspectorStore.fridaInfo = info
        }
    }

    // MARK: - Runtime Diagnostics, JIT-Less Method Tracer & Memory Peek API

    func fetchRuntimeDiagnostics(redact: Bool = true) async throws -> LCDebugRuntimeDiagnostics {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/runtime/diagnostics"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [URLQueryItem(name: "redact", value: redact ? "1" : "0")]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        var req = authorizedRequest(url: url, method: "GET")
        req.timeoutInterval = 20
        return try await sendAndDecode(request: req, as: LCDebugRuntimeDiagnostics.self)
    }

    func startMethodTrace(className: String, selectorName: String) async throws -> LCDebugTraceMutationResult {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let payload: [String: String] = [
            "class": className,
            "selector": selectorName
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else {
            throw LCDebugClientError.encodingFailed
        }
        var req = authorizedRequest(
            url: base.appendingPathComponent("api/trace"),
            method: "POST",
            contentType: "application/json"
        )
        req.httpBody = bodyData
        return try await sendAndDecodeAllowing400(request: req, as: LCDebugTraceMutationResult.self)
    }

    func stopMethodTrace(className: String? = nil, selectorName: String? = nil) async throws -> LCDebugTraceMutationResult {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/trace"), resolvingAgainstBaseURL: false)
        var items: [URLQueryItem] = []
        if let className, !className.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "class", value: className))
        }
        if let selectorName, !selectorName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "selector", value: selectorName))
        }
        if !items.isEmpty {
            comp?.queryItems = items
        }
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "DELETE")
        return try await sendAndDecodeAllowing400(request: req, as: LCDebugTraceMutationResult.self)
    }

    func fetchTraceSnapshot() async throws -> LCDebugTraceSnapshot {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let req = authorizedRequest(url: base.appendingPathComponent("api/trace"), method: "GET")
        let snapshot = try await sendAndDecode(request: req, as: LCDebugTraceSnapshot.self)
        if let events = snapshot.events {
            inspectorStore.replaceTraceEvents(events)
        }
        return snapshot
    }

    func peekMemory(
        address: String? = nil,
        image: String? = nil,
        unslidOffset: String? = nil,
        length: Int = 64
    ) async throws -> LCDebugMemoryPeekResult {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/mempeek"), resolvingAgainstBaseURL: false)
        var items: [URLQueryItem] = []
        if let address, !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "addr", value: address))
        }
        if let image, !image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "image", value: image))
        }
        if let unslidOffset, !unslidOffset.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "unslid_offset", value: unslidOffset))
        }
        let clampedLen = min(max(1, length), 4096)
        items.append(URLQueryItem(name: "length", value: String(clampedLen)))
        comp?.queryItems = items
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET")
        return try await sendAndDecodeAllowing400(request: req, as: LCDebugMemoryPeekResult.self)
    }

    // MARK: - Agent-Ready Screenshot, UI Driver & Test Events API

    func captureScreenshot(
        includeTree: Bool = true,
        maxWidth: Int = 720,
        includeImage: Bool = true,
        format: String = "jpeg",
        quality: Double = 0.78
    ) async throws -> LCDebugScreenshotResult {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/screenshot"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [
            URLQueryItem(name: "tree", value: includeTree ? "1" : "0"),
            URLQueryItem(name: "maxWidth", value: String(max(0, maxWidth))),
            URLQueryItem(name: "image", value: includeImage ? "1" : "0"),
            URLQueryItem(name: "format", value: format),
            URLQueryItem(name: "quality", value: String(format: "%.2f", min(max(0.2, quality), 1.0)))
        ]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        var req = authorizedRequest(url: url, method: "GET")
        req.timeoutInterval = 20
        return try await sendAndDecode(request: req, as: LCDebugScreenshotResult.self)
    }

    func driveUI(steps: [LCDebugDriveStep]) async throws -> LCDebugDriveResult {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let payload = LCDebugDriveRequestPayload(steps: steps)
        let bodyData: Data
        do {
            bodyData = try encoder.encode(payload)
        } catch {
            throw LCDebugClientError.encodingFailed
        }
        var req = authorizedRequest(
            url: base.appendingPathComponent("api/drive"),
            method: "POST",
            contentType: "application/json",
            timeout: Self.extendedRequestTimeout
        )
        req.httpBody = bodyData
        return try await sendAndDecode(request: req, as: LCDebugDriveResult.self)
    }

    func fetchTestEvents() async throws -> LCDebugTestEventsResult {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let req = authorizedRequest(url: base.appendingPathComponent("api/tests"), method: "GET")
        return try await sendAndDecode(request: req, as: LCDebugTestEventsResult.self)
    }

    // MARK: - Rich FLEX Runtime Inspection, Heap, Notifications, DB/FS & JIT-Less JS Scripting API

    private static func looksLikeHexOrRawAddress(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("0x") {
            return true
        }
        if UInt64(trimmed) != nil {
            return true
        }
        return false
    }

    func fetchRichViewHierarchy(maxDepth: Int = 16) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let clampedDepth = min(max(1, maxDepth), 32)
        var comp = URLComponents(url: base.appendingPathComponent("api/hierarchy"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [
            URLQueryItem(name: "rich", value: "1"),
            URLQueryItem(name: "maxDepth", value: String(clampedDepth))
        ]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: 20)
        return try await sendJSONValue(request: req)
    }

    func inspectRuntimeObject(handleOrAddr: String) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let trimmed = handleOrAddr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LCDebugClientError.invalidURL
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/object/inspect"), resolvingAgainstBaseURL: false)
        if Self.looksLikeHexOrRawAddress(trimmed) {
            comp?.queryItems = [URLQueryItem(name: "addr", value: trimmed)]
        } else {
            comp?.queryItems = [URLQueryItem(name: "handle", value: trimmed)]
        }
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: Self.defaultRequestTimeout)
        return try await sendJSONValue(request: req)
    }

    func evaluateRuntimeKVC(handleOrAddr: String, keyPath: String) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let trimmedTarget = handleOrAddr.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPath = keyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTarget.isEmpty, !trimmedPath.isEmpty else {
            throw LCDebugClientError.invalidURL
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/object/kvc"), resolvingAgainstBaseURL: false)
        var items: [URLQueryItem] = [
            URLQueryItem(name: "handle", value: trimmedTarget),
            URLQueryItem(name: "path", value: trimmedPath)
        ]
        if Self.looksLikeHexOrRawAddress(trimmedTarget) {
            items.append(URLQueryItem(name: "addr", value: trimmedTarget))
        }
        comp?.queryItems = items
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: Self.defaultRequestTimeout)
        return try await sendJSONValue(request: req)
    }

    func chooseHeapInstances(
        className: String,
        includeSubclasses: Bool = true,
        limit: Int = 50
    ) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let trimmedClass = className.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedClass.isEmpty else {
            throw LCDebugClientError.invalidURL
        }
        let clampedLimit = min(max(1, limit), 200)
        var comp = URLComponents(url: base.appendingPathComponent("api/heap/instances"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [
            URLQueryItem(name: "class", value: trimmedClass),
            URLQueryItem(name: "subclasses", value: includeSubclasses ? "1" : "0"),
            URLQueryItem(name: "limit", value: String(clampedLimit))
        ]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: Self.extendedRequestTimeout)
        return try await sendJSONValue(request: req)
    }

    func fetchHeapSnapshot(appOnly: Bool = true, limit: Int = 100) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let clampedLimit = min(max(1, limit), 500)
        var comp = URLComponents(url: base.appendingPathComponent("api/heap/snapshot"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [
            URLQueryItem(name: "appOnly", value: appOnly ? "1" : "0"),
            URLQueryItem(name: "limit", value: String(clampedLimit))
        ]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: Self.extendedRequestTimeout)
        return try await sendJSONValue(request: req)
    }

    func findHeapReferences(handleOrAddr: String, limit: Int = 50) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let trimmed = handleOrAddr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LCDebugClientError.invalidURL
        }
        let clampedLimit = min(max(1, limit), 200)
        var comp = URLComponents(url: base.appendingPathComponent("api/heap/refs"), resolvingAgainstBaseURL: false)
        var items: [URLQueryItem] = [
            URLQueryItem(name: "handle", value: trimmed),
            URLQueryItem(name: "limit", value: String(clampedLimit))
        ]
        if Self.looksLikeHexOrRawAddress(trimmed) {
            items.append(URLQueryItem(name: "addr", value: trimmed))
        }
        comp?.queryItems = items
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: Self.extendedRequestTimeout)
        return try await sendJSONValue(request: req)
    }

    func fetchNotificationObservers(
        appOnly: Bool = true,
        leakedOnly: Bool = false,
        limit: Int = 100
    ) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let clampedLimit = min(max(1, limit), 500)
        var comp = URLComponents(url: base.appendingPathComponent("api/notifications/observers"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [
            URLQueryItem(name: "appOnly", value: appOnly ? "1" : "0"),
            URLQueryItem(name: "leakedOnly", value: leakedOnly ? "1" : "0"),
            URLQueryItem(name: "limit", value: String(clampedLimit))
        ]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: 20)
        return try await sendJSONValue(request: req)
    }

    func listRuntimeDatabases() async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let req = authorizedRequest(
            url: base.appendingPathComponent("api/databases"),
            method: "GET",
            timeout: 20
        )
        return try await sendJSONValue(request: req)
    }

    func queryRuntimeDatabase(path: String, sql: String, maxRows: Int = 100) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let clampedMaxRows = min(max(1, maxRows), 500)
        let payload: [String: Any] = [
            "path": path,
            "sql": sql,
            "maxRows": clampedMaxRows
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else {
            throw LCDebugClientError.encodingFailed
        }
        var req = authorizedRequest(
            url: base.appendingPathComponent("api/databases/query"),
            method: "POST",
            contentType: "application/json",
            timeout: 25
        )
        req.httpBody = bodyData
        return try await sendJSONValue(request: req)
    }

    func listRuntimeSandboxFiles(relativePath: String = "") async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/fs/list"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [URLQueryItem(name: "path", value: relativePath)]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: 15)
        return try await sendJSONValue(request: req)
    }

    func readRuntimeSandboxFile(relativePath: String, maxBytes: Int = 32768) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let clampedBytes = min(max(256, maxBytes), 65536)
        var comp = URLComponents(url: base.appendingPathComponent("api/fs/read"), resolvingAgainstBaseURL: false)
        comp?.queryItems = [
            URLQueryItem(name: "path", value: relativePath),
            URLQueryItem(name: "maxBytes", value: String(clampedBytes))
        ]
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "GET", timeout: 15)
        return try await sendJSONValue(request: req)
    }

    func evaluateDebugScript(
        source: String,
        persistHooks: Bool = false,
        timeoutSeconds: Double = 5
    ) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let clampedTimeout = min(max(0.5, timeoutSeconds), 30.0)
        let payload: [String: Any] = [
            "source": source,
            "persistHooks": persistHooks,
            "timeoutSeconds": clampedTimeout
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else {
            throw LCDebugClientError.encodingFailed
        }
        var req = authorizedRequest(
            url: base.appendingPathComponent("api/script/eval"),
            method: "POST",
            contentType: "application/json",
            timeout: max(Self.extendedRequestTimeout, clampedTimeout + 10)
        )
        req.httpBody = bodyData
        return try await sendJSONValue(request: req)
    }

    func startDebugScript(source: String, timeoutSeconds: Double = 5) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let clampedTimeout = min(max(0.5, timeoutSeconds), 30.0)
        let payload: [String: Any] = [
            "source": source,
            "timeoutSeconds": clampedTimeout
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else {
            throw LCDebugClientError.encodingFailed
        }
        var req = authorizedRequest(
            url: base.appendingPathComponent("api/script/start"),
            method: "POST",
            contentType: "application/json",
            timeout: max(Self.extendedRequestTimeout, clampedTimeout + 10)
        )
        req.httpBody = bodyData
        return try await sendJSONValue(request: req)
    }

    func listDebugScripts() async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        let req = authorizedRequest(
            url: base.appendingPathComponent("api/script"),
            method: "GET",
            timeout: Self.extendedRequestTimeout
        )
        return try await sendJSONValue(request: req)
    }

    func stopDebugScript(id: String? = nil, stopAll: Bool = false) async throws -> LCJSONValue {
        guard let base = baseURL else {
            throw LCDebugClientError.notConnected
        }
        var comp = URLComponents(url: base.appendingPathComponent("api/script"), resolvingAgainstBaseURL: false)
        var items: [URLQueryItem] = []
        if stopAll {
            items.append(URLQueryItem(name: "all", value: "1"))
        } else if let id, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "id", value: id.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        if !items.isEmpty {
            comp?.queryItems = items
        }
        guard let url = comp?.url else {
            throw LCDebugClientError.invalidURL
        }
        let req = authorizedRequest(url: url, method: "DELETE", timeout: Self.extendedRequestTimeout)
        return try await sendJSONValue(request: req)
    }

    // MARK: - JIT Attachment (Child LiveProcess PID)

    private static func encodeQueryValue(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: strictQueryValueAllowed) ?? value
    }

    private static func buildStrictURL(scheme: String, host: String, queryItems: [(String, String)]) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        if !queryItems.isEmpty {
            components.percentEncodedQuery = queryItems
                .map { "\(encodeQueryValue($0.0))=\(encodeQueryValue($0.1))" }
                .joined(separator: "&")
        }
        return components.url
    }

    private func launchEnablerInSecondaryLC(
        schemeToMatch: String,
        innerURL: URL,
        enablerDisplayName: String
    ) async -> Bool {
        let model = DataManager.shared.model
        var candidateLists = [model.apps]
        if model.isHiddenAppUnlocked || !LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding") {
            candidateLists.append(model.hiddenApps)
        }

        var appToLaunch: LCAppModel? = nil
        appLoop:
        for appList in candidateLists {
            for app in appList {
                if let schemes = app.appInfo.urlSchemes() {
                    for scheme in schemes {
                        if let schemeStr = scheme as? String, schemeStr == schemeToMatch {
                            appToLaunch = app
                            break appLoop
                        }
                    }
                }
            }
        }

        guard let appToLaunch else {
            jitStatusBanner = "\(enablerDisplayName) is not installed in LiveContainer."
            return false
        }
        guard appToLaunch.uiIsShared else {
            jitStatusBanner = "\(enablerDisplayName) is installed in LiveContainer, but must be converted to a shared app."
            return false
        }

        var freeScheme = LCSharedUtils.getContainerUsingLCScheme(withFolderName: appToLaunch.uiDefaultDataFolder)
        if freeScheme == nil {
            LCUtils.forEachInstalledLC(isFree: true) { scheme, shouldBreak in
                freeScheme = scheme
                shouldBreak = true
            }
        }
        guard let freeScheme else {
            jitStatusBanner = "No free LiveContainer is available for \(enablerDisplayName). Close another LiveContainer or choose another JIT method."
            return false
        }

        let encodedInner = Data(innerURL.absoluteString.utf8).base64EncodedString()
        guard let launchURL = Self.buildStrictURL(
            scheme: freeScheme,
            host: "open-url",
            queryItems: [("url", encodedInner)]
        ) else {
            jitStatusBanner = "Failed to build \(enablerDisplayName) handoff URL."
            return false
        }

        LCUtils.appGroupUserDefault.set(freeScheme, forKey: "LCLaunchExtensionScheme")
        LCUtils.appGroupUserDefault.set(appToLaunch.appInfo.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
        LCUtils.appGroupUserDefault.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
        await UIApplication.shared.open(launchURL)
        return true
    }

    func attachJIT(for appModel: LCAppModel) async {
        let pid = telemetryStore.pid > 0 ? telemetryStore.pid : Int(expectedPID)
        guard pid > 0 else {
            jitStatusBanner = "Waiting for guest process PID…"
            return
        }

        let groupDefaults = UserDefaults.lcShared() ?? LCUtils.appGroupUserDefault
        let enabler = JITEnablerType.resolved(from: groupDefaults)
        let bundleId = Bundle.main.bundleIdentifier ?? ""
        let rawScript = appModel.jitLaunchScriptJs?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyScript = (rawScript?.isEmpty == false) ? rawScript : nil

        switch enabler {
        case .builtIn:
            jitStatusBanner = "Attaching Built-In JIT to PID \(pid)…"
            await LCBuiltInJITService.shared.attachToLiveProcessWithScript(
                pid: pid,
                bundleID: appModel.bundleIdentifier,
                appName: appModel.displayName,
                script: nonEmptyScript
            )
            switch LCBuiltInJITService.shared.state {
            case .active(let activePID, _, _, let mode):
                jitStatusBanner = "Built-In JIT active on PID \(activePID) (\(mode))."
            case .failed(let reason):
                jitStatusBanner = "Built-In JIT failed: \(reason)"
            case .idle:
                jitStatusBanner = "Built-In JIT enabled on PID \(pid)."
            case .connecting(let msg), .attaching(let msg):
                jitStatusBanner = msg
            }

        case .StosDebug, .StosDebugLC:
            var queryItems: [(String, String)] = [
                ("bundleId", bundleId),
                ("appName", appModel.displayName),
                ("pid", String(pid))
            ]
            if enabler == .StosDebugLC {
                queryItems.append(("relaunchApp", "false"))
            }
            queryItems.append(("forcePID", "true"))
            if let script = nonEmptyScript {
                queryItems.append(("script", script))
            }
            guard let url = Self.buildStrictURL(scheme: "stosdebug", host: "enableJIT", queryItems: queryItems) else {
                jitStatusBanner = "Failed to build StosDebug URL for PID \(pid)."
                return
            }
            if enabler == .StosDebugLC {
                if await launchEnablerInSecondaryLC(schemeToMatch: "stosdebug", innerURL: url, enablerDisplayName: "StosDebug") {
                    jitStatusBanner = "Requested JIT via StosDebug (LiveContainer) for PID \(pid)."
                }
            } else {
                await UIApplication.shared.open(url)
                jitStatusBanner = "Requested JIT via StosDebug for PID \(pid)."
            }

        case .StikJIT, .StikJITLC:
            var queryItems: [(String, String)] = [
                ("bundle-id", bundleId),
                ("pid", String(pid))
            ]
            if let script = nonEmptyScript {
                queryItems.append(("script-data", script))
            }
            guard let url = Self.buildStrictURL(scheme: "stikjit", host: "enable-jit", queryItems: queryItems) else {
                jitStatusBanner = "Failed to build StikDebug URL for PID \(pid)."
                return
            }
            if enabler == .StikJITLC {
                if await launchEnablerInSecondaryLC(schemeToMatch: "stikjit", innerURL: url, enablerDisplayName: "StikDebug") {
                    jitStatusBanner = "Requested JIT via StikDebug (LiveContainer) for PID \(pid)."
                }
            } else {
                await UIApplication.shared.open(url)
                jitStatusBanner = "Requested JIT via StikDebug for PID \(pid)."
            }

        case .SideStore:
            guard let url = Self.buildStrictURL(
                scheme: "sidestore",
                host: "enable-jit",
                queryItems: [
                    ("bundle-id", bundleId),
                    ("pid", String(pid))
                ]
            ) else {
                jitStatusBanner = "Failed to build SideStore URL for PID \(pid)."
                return
            }
            await UIApplication.shared.open(url)
            jitStatusBanner = "Requested JIT via SideStore for PID \(pid)."

        case .SideJITServer:
            let serverAddress = (groupDefaults.string(forKey: "LCSideJITServerAddress") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let deviceUDID = (groupDefaults.string(forKey: "LCDeviceUDID") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !serverAddress.isEmpty, !deviceUDID.isEmpty,
                  var components = URLComponents(string: serverAddress) else {
                jitStatusBanner = "Configure SideJITServer address and Device UDID in Settings first."
                return
            }
            let rawBasePath = components.percentEncodedPath
            let basePath = rawBasePath.hasSuffix("/") ? String(rawBasePath.dropLast()) : rawBasePath
            let encodedUDID = Self.encodeQueryValue(deviceUDID)
            let encodedBundle = Self.encodeQueryValue(bundleId)
            components.percentEncodedPath = "\(basePath)/\(encodedUDID)/\(encodedBundle)"
            components.percentEncodedQuery = "pid=\(Self.encodeQueryValue(String(pid)))"
            guard let targetURL = components.url else {
                jitStatusBanner = "Failed to construct SideJITServer URL."
                return
            }
            jitStatusBanner = "Contacting SideJITServer for PID \(pid)…"
            do {
                let (data, _) = try await URLSession.shared.data(for: URLRequest(url: targetURL))
                let reply = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                jitStatusBanner = reply.isEmpty ? "SideJITServer responded for PID \(pid)." : reply
            } catch {
                jitStatusBanner = "Failed to contact SideJITServer: \(error.localizedDescription)"
            }

        case .JITStreamerEBLegacy:
            jitStatusBanner = "JitStreamer-EB Legacy only supports relaunch JIT. Switch to Built-In JIT, StikDebug, StosDebug, SideStore, or SideJITServer to attach to live PID \(pid)."
        }
    }

    private func authorizedRequest(
        url: URL,
        method: String = "GET",
        contentType: String? = nil,
        timeout: TimeInterval = defaultRequestTimeout
    ) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        let token = telemetryStore.authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let contentType {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func sendJSONValue(request: URLRequest) async throws -> LCJSONValue {
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            if (http.statusCode == 400 || http.statusCode == 404 || http.statusCode == 422 || http.statusCode == 504),
               let decoded = try? decoder.decode(LCJSONValue.self, from: data) {
                return decoded
            }
            let bodyPreview = String(decoding: data.prefix(256), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw LCDebugClientError.httpStatus(http.statusCode, bodyPreview.isEmpty ? nil : bodyPreview)
        }
        do {
            return try decoder.decode(LCJSONValue.self, from: data)
        } catch {
            throw LCDebugClientError.decodingFailed(error.localizedDescription)
        }
    }

    private func sendAndDecode<T: Decodable>(request: URLRequest, as type: T.Type) async throws -> T {
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let bodyPreview = String(decoding: data.prefix(256), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw LCDebugClientError.httpStatus(http.statusCode, bodyPreview.isEmpty ? nil : bodyPreview)
        }
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw LCDebugClientError.decodingFailed(error.localizedDescription)
        }
    }

    private func sendAndDecodeAllowing400<T: Decodable>(request: URLRequest, as type: T.Type) async throws -> T {
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) && http.statusCode != 400 {
            let bodyPreview = String(decoding: data.prefix(256), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw LCDebugClientError.httpStatus(http.statusCode, bodyPreview.isEmpty ? nil : bodyPreview)
        }
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw LCDebugClientError.decodingFailed(error.localizedDescription)
        }
    }

    private func fetchJSON<T: Decodable>(url: URL) async -> T? {
        do {
            let (data, response) = try await session.data(for: authorizedRequest(url: url))
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            return try decoder.decode(T.self, from: data)
        } catch {
            return nil
        }
    }

    private func postAction(_ body: [String: Any]) async {
        guard let base = baseURL else { return }
        var req = authorizedRequest(
            url: base.appendingPathComponent("api/action"),
            method: "POST",
            contentType: "application/json"
        )
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await session.data(for: req)
    }
}
