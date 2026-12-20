//
//  LCDumpLibraryView.swift
//  LiveContainerSwiftUI
//
//  Organized Binary Dump Library: browse saved multi-target Mach-O/ObjC/Swift
//  dumps grouped by app bundle, track active dump progress, create new dumps
//  with profile selection, prune caches or old dumps, and compare two dumps.
//

import SwiftUI
import UIKit

// MARK: - Library Grouping & Maintenance Models

private struct LCDumpLibraryRowModel: Identifiable {
    let id: String
    let dumpId: String
    let displayName: String
    let bundleIdentifier: String?
    let versionSummary: String?
    let architecture: String?
    let profileName: String
    let timestampText: String
    let sortTimestamp: TimeInterval
    let formattedSize: String
    let totalBytes: Int64
    let prunableCacheBytes: Int64
    let targetCount: Int
    let objcCount: Int
    let swiftCount: Int
    let symbolCount: Int
    let encryptedTargets: Int
    let compatibilityIssues: Int
}

private struct LCDumpLibraryGroup: Identifiable {
    let id: String
    let title: String
    let bundleIdentifier: String?
    let rows: [LCDumpLibraryRowModel]
}

private struct LCDumpLibrarySummaryMetrics {
    let dumpCount: Int
    let totalBytes: Int64
    let prunableCacheBytes: Int64
    let totalObjCClasses: Int
    let totalSwiftTypes: Int
}

private enum LCDumpMaintenanceAction: Identifiable {
    case keepLatestPerApp
    case deleteOlderThan30Days

    var id: String {
        switch self {
        case .keepLatestPerApp: return "keepLatest"
        case .deleteOlderThan30Days: return "olderThan30"
        }
    }

    var title: String {
        switch self {
        case .keepLatestPerApp:
            return "Keep Only Latest Dump Per App?"
        case .deleteOlderThan30Days:
            return "Delete Dumps Older Than 30 Days?"
        }
    }

    var confirmButtonTitle: String {
        switch self {
        case .keepLatestPerApp:
            return "Remove Older Duplicates"
        case .deleteOlderThan30Days:
            return "Delete Old Dumps"
        }
    }

    var message: String {
        switch self {
        case .keepLatestPerApp:
            return "Older dumps for apps that have multiple snapshots will be permanently deleted. The newest dump for each bundle identifier is kept."
        case .deleteOlderThan30Days:
            return "All binary dumps created more than 30 days ago will be permanently removed from disk."
        }
    }
}

private struct LCDumpDiffRequest: Identifiable {
    let id = UUID()
    let initialOldDumpId: String?
    let initialNewDumpId: String?
}

// MARK: - Main Dump Library View

/// Top-level Organized Binary Dump Library.
///
/// Works both when pushed onto a ``NavigationStack`` (or embedded in a hub)
/// and when presented modally (`showsDoneButton: true`).
struct LCDumpLibraryView: View {
    let showsDoneButton: Bool
    let onAskAgent: ((String) -> Void)?
    let initialDumpIdToOpen: String?
    let onConsumedInitialDumpId: (() -> Void)?

    private let store = LCDumpStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var searchQuery = ""
    @State private var groupedSections: [LCDumpLibraryGroup] = []
    @State private var summaryMetrics = LCDumpLibrarySummaryMetrics(
        dumpCount: 0,
        totalBytes: 0,
        prunableCacheBytes: 0,
        totalObjCClasses: 0,
        totalSwiftTypes: 0
    )

    @State private var showNewDumpSheet = false
    @State private var diffRequest: LCDumpDiffRequest?
    @State private var pendingDeleteRow: LCDumpLibraryRowModel?
    @State private var pendingMaintenance: LCDumpMaintenanceAction?
    @State private var selectedDumpForNavigation: LCDumpNavigationTarget?
    @State private var isRunningMaintenance = false
    @State private var toastMessage: String?
    @State private var errorAlertMessage: String?

    init(
        showsDoneButton: Bool = false,
        onAskAgent: ((String) -> Void)? = nil,
        initialDumpIdToOpen: String? = nil,
        onConsumedInitialDumpId: (() -> Void)? = nil
    ) {
        self.showsDoneButton = showsDoneButton
        self.onAskAgent = onAskAgent
        self.initialDumpIdToOpen = initialDumpIdToOpen
        self.onConsumedInitialDumpId = onConsumedInitialDumpId
    }

    private var entriesSignature: String {
        store.entries.map { entry in
            "\(entry.dumpId)|\(entry.totalBytes)|\(entry.prunableCacheBytes)|\(entry.targetCount)|\(entry.totalObjCClasses)|\(entry.totalSwiftTypes)"
        }.joined(separator: ";")
    }

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(spacing: 0) {
            if store.isDumping {
                LCDumpProgressBanner(
                    progress: store.activeProgress,
                    onCancel: { store.cancelActiveDump() }
                )
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 6)
            }

            if groupedSections.isEmpty {
                if !trimmedSearchQuery.isEmpty {
                    ContentUnavailableView.search(text: searchQuery)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background {
                            Color(.systemGroupedBackground)
                                .ignoresSafeArea()
                        }
                } else {
                    VStack(spacing: 0) {
                        if let lastError = store.lastError, !lastError.isEmpty {
                            LCDumpStoreErrorBanner(message: lastError)
                                .padding(.horizontal, 16)
                                .padding(.top, 8)
                        }

                        LCDumpLibraryEmptyState(
                            isDumping: store.isDumping,
                            onCreateDump: { showNewDumpSheet = true }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .background {
                        Color(.systemGroupedBackground)
                            .ignoresSafeArea()
                    }
                }
            } else {
                List {
                    if let lastError = store.lastError, !lastError.isEmpty {
                        Section {
                            LCDumpStoreErrorRow(message: lastError)
                        }
                    }

                    LCDumpLibrarySummarySection(
                        dumpCount: summaryMetrics.dumpCount,
                        totalBytes: summaryMetrics.totalBytes,
                        prunableCacheBytes: summaryMetrics.prunableCacheBytes,
                        totalObjCClasses: summaryMetrics.totalObjCClasses,
                        totalSwiftTypes: summaryMetrics.totalSwiftTypes,
                        isPruning: isRunningMaintenance,
                        onPruneCaches: {
                            Task { await runPruneCaches() }
                        }
                    )

                    ForEach(groupedSections) { group in
                        Section {
                            ForEach(group.rows) { row in
                                NavigationLink {
                                    LCDumpDetailView(
                                        dumpId: row.dumpId,
                                        initialTitle: row.displayName,
                                        onAskAgent: onAskAgent
                                    )
                                } label: {
                                    LCDumpLibraryRowView(
                                        displayName: row.displayName,
                                        versionSummary: row.versionSummary,
                                        architecture: row.architecture,
                                        profileName: row.profileName,
                                        timestampText: row.timestampText,
                                        formattedSize: row.formattedSize,
                                        targetCount: row.targetCount,
                                        objcCount: row.objcCount,
                                        swiftCount: row.swiftCount,
                                        symbolCount: row.symbolCount,
                                        encryptedTargets: row.encryptedTargets,
                                        compatibilityIssues: row.compatibilityIssues
                                    )
                                }
                                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                    if let onAskAgent {
                                        Button {
                                            onAskAgent(askAgentPrompt(for: row))
                                        } label: {
                                            Label("Ask Agent", systemImage: "sparkles")
                                        }
                                        .tint(.accentColor)
                                    }
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        pendingDeleteRow = row
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                                .contextMenu {
                                    if let onAskAgent {
                                        Button("Ask Agent to Analyze", systemImage: "sparkles") {
                                            onAskAgent(askAgentPrompt(for: row))
                                        }
                                    }
                                    if store.entries.count >= 2 {
                                        Button("Compare With Another Dump…", systemImage: "arrow.left.arrow.right") {
                                            openDiffPreselecting(row.dumpId)
                                        }
                                    }
                                    Button("Delete Dump", systemImage: "trash", role: .destructive) {
                                        pendingDeleteRow = row
                                    }
                                }
                            }
                        } header: {
                            LCDumpGroupHeaderView(
                                title: group.title,
                                bundleIdentifier: group.bundleIdentifier,
                                dumpCount: group.rows.count
                            )
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .refreshable {
                    await store.reloadIndex()
                    rebuildSections()
                }
            }
        }
        .navigationTitle("Dump Library")
        .navigationBarTitleDisplayMode(showsDoneButton ? .large : .inline)
        .searchable(text: $searchQuery, prompt: "Search apps, bundle IDs, arch")
        .toolbar {
            if showsDoneButton {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
            }

            if isRunningMaintenance {
                ToolbarItem(placement: .topBarTrailing) {
                    ProgressView()
                        .accessibilityLabel("Running storage maintenance")
                }
            }

            ToolbarOverflowMenu {
                Button(
                    summaryMetrics.prunableCacheBytes > 0
                        ? "Prune Caches (\(LCDumpDisplayHelpers.formatBytes(summaryMetrics.prunableCacheBytes)))"
                        : "Prune FTS & Raw String Caches",
                    systemImage: "sparkles"
                ) {
                    Task { await runPruneCaches() }
                }
                .disabled(isRunningMaintenance || summaryMetrics.prunableCacheBytes <= 0)

                Button("Keep Only Latest Per App", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90") {
                    pendingMaintenance = .keepLatestPerApp
                }
                .disabled(isRunningMaintenance || store.entries.count < 2)

                Button("Delete Older Than 30 Days", systemImage: "calendar.badge.minus", role: .destructive) {
                    pendingMaintenance = .deleteOlderThan30Days
                }
                .disabled(isRunningMaintenance || store.entries.isEmpty)

                Divider()

                Button("Compare Two Dumps…", systemImage: "arrow.left.arrow.right") {
                    diffRequest = LCDumpDiffRequest(initialOldDumpId: nil, initialNewDumpId: nil)
                }
                .disabled(isRunningMaintenance || store.entries.count < 2)

                Button("Reload Index", systemImage: "arrow.clockwise") {
                    Task {
                        await store.reloadIndex()
                        rebuildSections()
                    }
                }
                .disabled(isRunningMaintenance)
            }

            ToolbarItem(placement: .topBarPinnedTrailing) {
                Button {
                    showNewDumpSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(store.isDumping)
                .accessibilityLabel("New Organized Dump")
                .accessibilityHint("Select an installed app and dump profile")
            }
        }
        .navigationDestination(item: $selectedDumpForNavigation) { target in
            LCDumpDetailView(
                dumpId: target.dumpId,
                initialTitle: target.displayName,
                onAskAgent: onAskAgent
            )
        }
        .sheet(isPresented: $showNewDumpSheet) {
            LCDumpCreateSheet(
                fixedSource: nil,
                onDumpCreated: { manifest in
                    selectedDumpForNavigation = LCDumpNavigationTarget(
                        dumpId: manifest.dumpId,
                        displayName: manifest.displayName
                    )
                }
            )
        }
        .sheet(item: $diffRequest) { request in
            LCDumpDiffSheet(
                entries: store.entries,
                initialOldDumpId: request.initialOldDumpId,
                initialNewDumpId: request.initialNewDumpId
            )
        }
        .confirmationDialog("Delete Binary Dump?", item: $pendingDeleteRow, titleVisibility: .visible) { row in
            Button("Delete \"\(row.displayName)\"", role: .destructive) {
                Task { await deleteDump(dumpId: row.dumpId, name: row.displayName) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { row in
            Text("This removes the organized dump (\(row.formattedSize)), its headers, FTS index, and notes from disk.")
        }
        .confirmationDialog(
            pendingMaintenance?.title ?? "Confirm Maintenance",
            item: $pendingMaintenance,
            titleVisibility: .visible
        ) { action in
            Button(action.confirmButtonTitle, role: .destructive) {
                Task { await runMaintenance(action) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(action.message)
        }
        .alert("Action Failed", item: $errorAlertMessage) { message in
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .overlay(alignment: .bottom) {
            if let toastMessage {
                Text(toastMessage)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .animation(.snappy(duration: 0.25), value: toastMessage)
        .task {
            await store.reloadIndex()
            rebuildSections()
        }
        .task(id: initialDumpIdToOpen) {
            await consumeInitialDumpIdIfNeeded()
        }
        .task(id: "\(entriesSignature)#\(searchQuery)") {
            rebuildSections()
        }
        .task(id: toastMessage) {
            guard toastMessage != nil else { return }
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.25)) {
                toastMessage = nil
            }
        }
    }

    // MARK: - Derived Collection Builder

    private func rebuildSections() {
        let allEntries = store.entries
        var totalBytes: Int64 = 0
        var prunableBytes: Int64 = 0
        var totalObjC = 0
        var totalSwift = 0

        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        var rowModels: [LCDumpLibraryRowModel] = []
        rowModels.reserveCapacity(allEntries.count)

        for entry in allEntries {
            let entryTotal = Int64(clamping: entry.totalBytes)
            let entryPrunable = Int64(clamping: entry.prunableCacheBytes)
            totalBytes += entryTotal
            prunableBytes += entryPrunable
            totalObjC += entry.totalObjCClasses
            totalSwift += entry.totalSwiftTypes

            let bundleId = LCDumpDisplayHelpers.nonEmpty(entry.bundleIdentifier)
            let version = LCDumpDisplayHelpers.nonEmpty(entry.version)
            let build = LCDumpDisplayHelpers.nonEmpty(entry.build)
            let arch = LCDumpDisplayHelpers.nonEmpty(entry.architecture)
            let profileTitle = LCDumpDisplayHelpers.profileName(entry.profile)

            if !query.isEmpty {
                let matches = entry.displayName.localizedCaseInsensitiveContains(query)
                    || (bundleId?.localizedCaseInsensitiveContains(query) ?? false)
                    || (arch?.localizedCaseInsensitiveContains(query) ?? false)
                    || profileTitle.localizedCaseInsensitiveContains(query)
                    || (version?.localizedCaseInsensitiveContains(query) ?? false)
                    || entry.dumpId.localizedCaseInsensitiveContains(query)
                if !matches {
                    continue
                }
            }

            rowModels.append(LCDumpLibraryRowModel(
                id: entry.dumpId,
                dumpId: entry.dumpId,
                displayName: entry.displayName,
                bundleIdentifier: bundleId,
                versionSummary: LCDumpDisplayHelpers.versionBadge(version: version, build: build),
                architecture: arch,
                profileName: profileTitle,
                timestampText: LCDumpDisplayHelpers.formatDate(entry.createdAt),
                sortTimestamp: LCDumpDisplayHelpers.sortTimestamp(entry.createdAt),
                formattedSize: LCDumpDisplayHelpers.formatBytes(entryTotal),
                totalBytes: entryTotal,
                prunableCacheBytes: entryPrunable,
                targetCount: entry.targetCount,
                objcCount: entry.totalObjCClasses,
                swiftCount: entry.totalSwiftTypes,
                symbolCount: entry.totalSymbols,
                encryptedTargets: LCDumpDisplayHelpers.countOf(entry.encryptedTargets),
                compatibilityIssues: LCDumpDisplayHelpers.countOf(entry.compatibilityIssues)
            ))
        }

        summaryMetrics = LCDumpLibrarySummaryMetrics(
            dumpCount: allEntries.count,
            totalBytes: totalBytes,
            prunableCacheBytes: prunableBytes,
            totalObjCClasses: totalObjC,
            totalSwiftTypes: totalSwift
        )

        var groupedByKey: [String: [LCDumpLibraryRowModel]] = [:]
        for row in rowModels {
            let groupKey = row.bundleIdentifier ?? "standalone::\(row.displayName)"
            groupedByKey[groupKey, default: []].append(row)
        }

        var groups: [LCDumpLibraryGroup] = groupedByKey.map { key, rows in
            let sortedRows = rows.sorted { lhs, rhs in
                if lhs.sortTimestamp != rhs.sortTimestamp {
                    return lhs.sortTimestamp > rhs.sortTimestamp
                }
                return lhs.dumpId > rhs.dumpId
            }
            let first = sortedRows.first
            return LCDumpLibraryGroup(
                id: key,
                title: first?.displayName ?? key,
                bundleIdentifier: first?.bundleIdentifier,
                rows: sortedRows
            )
        }

        groups.sort { lhs, rhs in
            let lTime = lhs.rows.first?.sortTimestamp ?? 0
            let rTime = rhs.rows.first?.sortTimestamp ?? 0
            if lTime != rTime {
                return lTime > rTime
            }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }

        groupedSections = groups
    }

    // MARK: - Actions

    private func consumeInitialDumpIdIfNeeded() async {
        guard let targetId = initialDumpIdToOpen?.trimmingCharacters(in: .whitespacesAndNewlines),
              !targetId.isEmpty else {
            return
        }

        await store.reloadIndex()
        guard !Task.isCancelled else { return }
        rebuildSections()

        if let entry = store.entries.first(where: { $0.dumpId == targetId }) {
            selectedDumpForNavigation = LCDumpNavigationTarget(
                dumpId: entry.dumpId,
                displayName: entry.displayName
            )
        } else {
            showToast("Dump not found")
        }
        onConsumedInitialDumpId?()
    }

    private func askAgentPrompt(for row: LCDumpLibraryRowModel) -> String {
        let bundlePart = row.bundleIdentifier.map { " (`\($0)`)" } ?? ""
        return "Analyze organized binary dump `\(row.dumpId)` for \(row.displayName)\(bundlePart). Review its manifest, highlight entitlements, ObjC/Swift surface, linked dylibs, and notable security or compatibility findings."
    }

    private func showToast(_ message: String) {
        withAnimation(.snappy(duration: 0.25)) {
            toastMessage = message
        }
    }

    private func openDiffPreselecting(_ dumpId: String) {
        let selectedEntry = store.entries.first { $0.dumpId == dumpId }
        let selectedBundleId = selectedEntry.flatMap { LCDumpDisplayHelpers.nonEmpty($0.bundleIdentifier) }
        let sameBundleOther = store.entries.first { candidate in
            candidate.dumpId != dumpId
                && LCDumpDisplayHelpers.nonEmpty(candidate.bundleIdentifier) == selectedBundleId
                && selectedBundleId != nil
        }
        let fallbackOther = store.entries.first { $0.dumpId != dumpId }

        if let selected = selectedEntry, let other = sameBundleOther ?? fallbackOther {
            let selectedTime = LCDumpDisplayHelpers.sortTimestamp(selected.createdAt)
            let otherTime = LCDumpDisplayHelpers.sortTimestamp(other.createdAt)
            if selectedTime < otherTime {
                diffRequest = LCDumpDiffRequest(
                    initialOldDumpId: selected.dumpId,
                    initialNewDumpId: other.dumpId
                )
            } else {
                diffRequest = LCDumpDiffRequest(
                    initialOldDumpId: other.dumpId,
                    initialNewDumpId: selected.dumpId
                )
            }
        } else {
            diffRequest = LCDumpDiffRequest(
                initialOldDumpId: (sameBundleOther ?? fallbackOther)?.dumpId,
                initialNewDumpId: dumpId
            )
        }
    }

    private func deleteDump(dumpId: String, name: String) async {
        do {
            try await store.deleteDump(dumpId: dumpId)
            rebuildSections()
            showToast("Deleted \(name)")
        } catch {
            errorAlertMessage = error.localizedDescription
        }
    }

    private func runPruneCaches() async {
        isRunningMaintenance = true
        defer { isRunningMaintenance = false }
        do {
            let reclaimed = try await store.pruneCaches()
            rebuildSections()
            showToast(
                reclaimed > 0
                    ? "Pruned \(LCDumpDisplayHelpers.formatBytes(reclaimed)) of caches"
                    : "No prunable caches found"
            )
        } catch {
            errorAlertMessage = error.localizedDescription
        }
    }

    private func runMaintenance(_ action: LCDumpMaintenanceAction) async {
        isRunningMaintenance = true
        defer { isRunningMaintenance = false }
        do {
            let removedCount: Int
            switch action {
            case .keepLatestPerApp:
                removedCount = try await store.keepOnlyLatestPerBundle()
            case .deleteOlderThan30Days:
                removedCount = try await store.deleteDumpsOlderThan(days: 30)
            }
            rebuildSections()
            showToast(
                removedCount == 0
                    ? "No dumps needed cleanup"
                    : "Removed \(removedCount) \(removedCount == 1 ? "dump" : "dumps")"
            )
        } catch {
            errorAlertMessage = error.localizedDescription
        }
    }
}
