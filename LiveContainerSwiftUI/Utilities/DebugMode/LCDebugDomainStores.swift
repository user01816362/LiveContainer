//
//  LCDebugDomainStores.swift
//  LiveContainerSwiftUI
//
//  Observable per-domain stores (Telemetry, Console, Network, Inspector) for Debug Studio.
//

import Foundation
import Observation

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
