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

// MARK: - Shared Dump UI Support Types

/// Navigation target used to push or present ``LCDumpDetailView`` without
/// requiring hashable conformance on manifest/index models.
struct LCDumpNavigationTarget: Identifiable, Hashable, Sendable {
    var id: String { dumpId }
    let dumpId: String
    let displayName: String
}

/// Wrapper for presenting a file URL via ``ActivityViewController``.
struct LCDumpShareItem: Identifiable, Sendable {
    var id: String { url.path }
    let url: URL
}

/// Pre-selected source descriptor passed to ``LCDumpCreateSheet`` (for example,
/// when dumping a specific app from ``LCAppBannerViewController``).
struct LCDumpSourceTarget: Identifiable, Hashable, Sendable {
    var id: String { sourceURL.path }
    let sourceURL: URL
    let displayName: String
    let bundleIdentifier: String?
    let version: String?
    let rootURL: URL?
    let needsSecurityScope: Bool
}

/// Pure formatting & representation helpers shared across Dump Library and Dump Detail views.
enum LCDumpDisplayHelpers {
    nonisolated static func formatBytes<T: BinaryInteger>(_ bytes: T) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    nonisolated static func formatCompactCount<T: BinaryInteger>(_ value: T) -> String {
        let count = Int64(clamping: value)
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        } else if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000.0)
        }
        return "\(count)"
    }

    nonisolated static func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        return nonEmpty(value)
    }

    nonisolated static func kindText(_ value: String) -> String {
        value
    }

    nonisolated static func kindText<T: RawRepresentable>(_ value: T) -> String where T.RawValue == String {
        value.rawValue
    }

    nonisolated static func scopeName(_ scope: LCDumpSearchScope) -> String {
        scope.displayName
    }

    nonisolated static func scopeName(_ scope: String) -> String {
        scope
    }

    nonisolated static func profileName(_ profile: LCDumpProfile) -> String {
        profile.displayName
    }

    nonisolated static func profileName(_ raw: String) -> String {
        raw
    }

    nonisolated static func asProfile(_ profile: LCDumpProfile) -> LCDumpProfile {
        profile
    }

    nonisolated static func asProfile(_ raw: String) -> LCDumpProfile {
        LCDumpProfile.allCases.first {
            $0.displayName.caseInsensitiveCompare(raw) == .orderedSame
        } ?? .standard
    }

    nonisolated static func formatAddress(_ address: UInt64) -> String? {
        address == 0 ? nil : String(format: "0x%llX", address)
    }

    nonisolated static func formatAddress(_ address: UInt64?) -> String? {
        guard let address else { return nil }
        return formatAddress(address)
    }

    nonisolated static func formatAddress(_ address: String) -> String? {
        nonEmpty(address)
    }

    nonisolated static func formatAddress(_ address: String?) -> String? {
        nonEmpty(address)
    }

    nonisolated static func formatDate(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    nonisolated static func formatDate(_ date: Date?) -> String {
        guard let date else { return "Unknown date" }
        return formatDate(date)
    }

    nonisolated static func formatDate(_ isoString: String) -> String {
        if let parsed = parseISO8601(isoString) {
            return formatDate(parsed)
        }
        return isoString
    }

    nonisolated static func formatDate(_ isoString: String?) -> String {
        guard let isoString, !isoString.isEmpty else { return "Unknown date" }
        return formatDate(isoString)
    }

    nonisolated static func sortTimestamp(_ date: Date) -> TimeInterval {
        date.timeIntervalSince1970
    }

    nonisolated static func sortTimestamp(_ date: Date?) -> TimeInterval {
        date?.timeIntervalSince1970 ?? 0
    }

    nonisolated static func sortTimestamp(_ isoString: String) -> TimeInterval {
        parseISO8601(isoString)?.timeIntervalSince1970 ?? 0
    }

    nonisolated static func sortTimestamp(_ isoString: String?) -> TimeInterval {
        guard let isoString else { return 0 }
        return sortTimestamp(isoString)
    }

    nonisolated static func countOf(_ value: Int) -> Int {
        value
    }

    nonisolated static func countOf<C: Collection>(_ value: C) -> Int {
        value.count
    }

    nonisolated static func stringsOf(_ value: Int) -> [String] {
        []
    }

    nonisolated static func stringsOf(_ value: [String]) -> [String] {
        value
    }

    nonisolated static func stringsOf(_ value: [String: String]) -> [String] {
        value.keys.sorted().map { "\($0): \(value[$0] ?? "")" }
    }

    nonisolated static func clampedFraction<T: BinaryFloatingPoint>(_ value: T) -> Double {
        min(max(Double(value), 0.0), 1.0)
    }

    nonisolated static func versionBadge(version: String?, build: String?) -> String? {
        let v = nonEmpty(version)
        let b = nonEmpty(build)
        switch (v, b) {
        case let (v?, b?) where v != b:
            return "v\(v) (\(b))"
        case let (v?, _):
            return "v\(v)"
        case let (nil, b?):
            return "Build \(b)"
        case (nil, nil):
            return nil
        }
    }

    nonisolated private static func parseISO8601(_ value: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = withFractional.date(from: value) {
            return parsed
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: value)
    }
}

/// Reusable semantic badge pill compatible with iOS 27 `@ContentBuilder` and Dynamic Type.
struct LCDumpBadgePill: View {
    let label: String
    let systemImage: String?
    let tint: Color

    init(_ label: String, systemImage: String? = nil, tint: Color) {
        self.label = label
        self.systemImage = systemImage
        self.tint = tint
    }

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            Text(label)
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background {
            Capsule()
                .fill(tint.opacity(0.14))
        }
    }
}

/// Reusable Liquid Glass active dump progress banner.
struct LCDumpProgressBanner: View {
    let progress: LCDumpProgress?
    var compact: Bool = false

    var body: some View {
        let phaseText = progress.map { LCDumpDisplayHelpers.kindText($0.phase) } ?? "Preparing dump…"
        let currentTarget = progress.flatMap { LCDumpDisplayHelpers.nonEmpty($0.currentTargetName) }
        let completed = progress?.completedTargets ?? 0
        let total = progress?.totalTargets ?? 0
        let fraction = progress.map { LCDumpDisplayHelpers.clampedFraction($0.fraction) } ?? 0

        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(phaseText)
                    .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                    .lineLimit(2)
                Spacer(minLength: 8)
                if total > 0 {
                    Text("\(completed)/\(total)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if let currentTarget {
                Text(currentTarget)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .tint(.accentColor)
        }
        .padding(compact ? 10 : 14)
        .glassEffect(.regular, in: .rect(cornerRadius: compact ? 14 : 18))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Binary dump in progress: \(phaseText)")
        .accessibilityValue(total > 0 ? "\(completed) of \(total) targets, \(Int(fraction * 100)) percent" : "\(Int(fraction * 100)) percent")
    }
}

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
    @State private var newlyCreatedDump: LCDumpNavigationTarget?
    @State private var isRunningMaintenance = false
    @State private var toastMessage: String?
    @State private var errorAlertMessage: String?

    init(showsDoneButton: Bool = false) {
        self.showsDoneButton = showsDoneButton
    }

    private var entriesSignature: String {
        store.entries.map { entry in
            "\(entry.dumpId)|\(entry.totalBytes)|\(entry.prunableCacheBytes)|\(entry.targetCount)|\(entry.totalObjCClasses)|\(entry.totalSwiftTypes)"
        }.joined(separator: ";")
    }

    var body: some View {
        List {
            if store.isDumping {
                Section {
                    LCDumpProgressBanner(progress: store.activeProgress)
                        .listRowInsets(EdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14))
                        .listRowBackground(Color.clear)
                }
            }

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

            if groupedSections.isEmpty {
                if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section {
                        ContentUnavailableView.search(text: searchQuery)
                            .frame(maxWidth: .infinity)
                            .listRowBackground(Color.clear)
                    }
                } else {
                    Section {
                        LCDumpLibraryEmptyState(
                            isDumping: store.isDumping,
                            onCreateDump: { showNewDumpSheet = true }
                        )
                        .listRowBackground(Color.clear)
                    }
                }
            } else {
                ForEach(groupedSections) { group in
                    Section {
                        ForEach(group.rows) { row in
                            NavigationLink {
                                LCDumpDetailView(dumpId: row.dumpId, initialTitle: row.displayName)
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
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    pendingDeleteRow = row
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                            .contextMenu {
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
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Dump Library")
        .navigationBarTitleDisplayMode(.large)
        .searchable(text: $searchQuery, prompt: "Search apps, bundle IDs, arch")
        .refreshable {
            await store.reloadIndex()
            rebuildSections()
        }
        .toolbar {
            if showsDoneButton {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                if isRunningMaintenance {
                    ProgressView()
                        .accessibilityLabel("Running storage maintenance")
                }

                Button {
                    showNewDumpSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(store.isDumping)
                .accessibilityLabel("New Organized Dump")
                .accessibilityHint("Select an installed app and dump profile")

                Menu {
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
                    .disabled(store.entries.count < 2)

                    Button("Reload Index", systemImage: "arrow.clockwise") {
                        Task {
                            await store.reloadIndex()
                            rebuildSections()
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Manage Storage and Tools")
            }
        }
        .navigationDestination(item: $newlyCreatedDump) { target in
            LCDumpDetailView(dumpId: target.dumpId, initialTitle: target.displayName)
        }
        .sheet(isPresented: $showNewDumpSheet) {
            LCDumpCreateSheet(
                fixedSource: nil,
                onDumpCreated: { manifest in
                    newlyCreatedDump = LCDumpNavigationTarget(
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
            }
        }
        .task {
            await store.reloadIndex()
            rebuildSections()
        }
        .task(id: "\(entriesSignature)#\(searchQuery)") {
            rebuildSections()
        }
        .task(id: toastMessage) {
            guard toastMessage != nil else { return }
            try? await Task.sleep(for: .seconds(2.2))
            toastMessage = nil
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

    private func openDiffPreselecting(_ dumpId: String) {
        let sameBundleOther = store.entries.first { candidate in
            candidate.dumpId != dumpId
                && LCDumpDisplayHelpers.nonEmpty(candidate.bundleIdentifier)
                    == LCDumpDisplayHelpers.nonEmpty(store.entries.first(where: { $0.dumpId == dumpId })?.bundleIdentifier)
        }
        let fallbackOther = store.entries.first { $0.dumpId != dumpId }
        diffRequest = LCDumpDiffRequest(
            initialOldDumpId: (sameBundleOther ?? fallbackOther)?.dumpId,
            initialNewDumpId: dumpId
        )
    }

    private func deleteDump(dumpId: String, name: String) async {
        do {
            try await store.deleteDump(dumpId: dumpId)
            rebuildSections()
            toastMessage = "Deleted \(name)"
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
            toastMessage = reclaimed > 0
                ? "Pruned \(LCDumpDisplayHelpers.formatBytes(reclaimed)) of caches"
                : "No prunable caches found"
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
            toastMessage = removedCount == 0
                ? "No dumps needed cleanup"
                : "Removed \(removedCount) \(removedCount == 1 ? "dump" : "dumps")"
        } catch {
            errorAlertMessage = error.localizedDescription
        }
    }
}

// MARK: - Library Child Section Views

private struct LCDumpStoreErrorRow: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Last Dump Warning")
                    .font(.subheadline.weight(.semibold))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct LCDumpLibrarySummarySection: View {
    let dumpCount: Int
    let totalBytes: Int64
    let prunableCacheBytes: Int64
    let totalObjCClasses: Int
    let totalSwiftTypes: Int
    let isPruning: Bool
    let onPruneCaches: () -> Void

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        LCDumpMetricTile(
                            title: "Dumps",
                            value: "\(dumpCount)",
                            systemImage: "archivebox.fill",
                            tint: .blue
                        )
                        LCDumpMetricTile(
                            title: "Disk Usage",
                            value: LCDumpDisplayHelpers.formatBytes(totalBytes),
                            systemImage: "internaldrive.fill",
                            tint: .indigo
                        )
                        LCDumpMetricTile(
                            title: "Prunable",
                            value: LCDumpDisplayHelpers.formatBytes(prunableCacheBytes),
                            systemImage: "sparkles",
                            tint: prunableCacheBytes > 0 ? .orange : .secondary
                        )
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("Saved Dumps", value: "\(dumpCount)")
                        LabeledContent("Disk Usage", value: LCDumpDisplayHelpers.formatBytes(totalBytes))
                        LabeledContent("Prunable Caches", value: LCDumpDisplayHelpers.formatBytes(prunableCacheBytes))
                    }
                    .font(.subheadline)
                }

                if dumpCount > 0 {
                    HStack(spacing: 8) {
                        Text("\(LCDumpDisplayHelpers.formatCompactCount(totalObjCClasses)) ObjC classes · \(LCDumpDisplayHelpers.formatCompactCount(totalSwiftTypes)) Swift types indexed")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        if prunableCacheBytes > 0 {
                            Button("Prune", action: onPruneCaches)
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.glass)
                                .disabled(isPruning)
                                .accessibilityHint("Removes rebuildable search and raw string caches")
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }
}

private struct LCDumpMetricTile: View {
    let title: String
    let value: String
    let systemImage: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(tint.opacity(0.09))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(value)")
    }
}

private struct LCDumpLibraryEmptyState: View {
    let isDumping: Bool
    let onCreateDump: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("No Organized Dumps", systemImage: "archivebox")
        } description: {
            Text("Create a searchable reverse-engineering dump of any installed app bundle, including ObjC/Swift headers, entitlements, symbols, and notes.")
        } actions: {
            Button("Create First Dump", systemImage: "plus", action: onCreateDump)
                .buttonStyle(.glassProminent)
                .disabled(isDumping)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }
}

private struct LCDumpGroupHeaderView: View {
    let title: String
    let bundleIdentifier: String?
    let dumpCount: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
                Text("\(dumpCount)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let bundleIdentifier {
                Text(bundleIdentifier)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textCase(nil)
            }
        }
        .textCase(nil)
    }
}

/// Unary list row representing one saved dump snapshot.
private struct LCDumpLibraryRowView: View {
    let displayName: String
    let versionSummary: String?
    let architecture: String?
    let profileName: String
    let timestampText: String
    let formattedSize: String
    let targetCount: Int
    let objcCount: Int
    let swiftCount: Int
    let symbolCount: Int
    let encryptedTargets: Int
    let compatibilityIssues: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(displayName)
                        .font(.headline)
                        .lineLimit(1)
                    if let versionSummary {
                        Text(versionSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(formattedSize)
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(displayName)
                        .font(.headline)
                    HStack(spacing: 6) {
                        if let versionSummary {
                            Text(versionSummary)
                        }
                        Text(formattedSize)
                            .monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Text(countsSummaryText)
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if let architecture {
                        LCDumpBadgePill(architecture, tint: .blue)
                    }
                    LCDumpBadgePill(profileName, tint: .indigo)
                    if targetCount > 1 {
                        LCDumpBadgePill("\(targetCount) targets", tint: .teal)
                    }
                    if encryptedTargets > 0 {
                        LCDumpBadgePill(
                            encryptedTargets == 1 ? "1 Encrypted" : "\(encryptedTargets) Encrypted",
                            systemImage: "lock.fill",
                            tint: .orange
                        )
                    }
                    if compatibilityIssues > 0 {
                        LCDumpBadgePill(
                            compatibilityIssues == 1 ? "1 Issue" : "\(compatibilityIssues) Issues",
                            systemImage: "exclamationmark.triangle.fill",
                            tint: .red
                        )
                    }
                }
            }

            Text(timestampText)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
    }

    private var countsSummaryText: String {
        let objcText = "\(LCDumpDisplayHelpers.formatCompactCount(objcCount)) ObjC"
        let swiftText = "\(LCDumpDisplayHelpers.formatCompactCount(swiftCount)) Swift"
        if symbolCount > 0 {
            return "\(objcText) · \(swiftText) · \(LCDumpDisplayHelpers.formatCompactCount(symbolCount)) Symbols"
        }
        return "\(objcText) · \(swiftText)"
    }

    private var accessibilitySummary: String {
        var parts = [displayName]
        if let versionSummary { parts.append(versionSummary) }
        if let architecture { parts.append(architecture) }
        parts.append(countsSummaryText)
        parts.append(formattedSize)
        if encryptedTargets > 0 { parts.append("\(encryptedTargets) encrypted targets") }
        if compatibilityIssues > 0 { parts.append("\(compatibilityIssues) compatibility issues") }
        parts.append(timestampText)
        return parts.joined(separator: ", ")
    }
}

// MARK: - Create New Dump Sheet

/// Reusable modal sheet for creating a new organized binary dump from either
/// a pre-selected app bundle or any installed LiveContainer app.
struct LCDumpCreateSheet: View {
    let fixedSource: LCDumpSourceTarget?
    let autoDismissOnCreate: Bool
    let onDumpCreated: ((LCDumpManifest) -> Void)?

    private let store = LCDumpStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var installedSources: [LCDumpSourceTarget] = []
    @State private var selectedSourceId: String = ""
    @State private var selectedProfile: LCDumpProfile = .standard
    @State private var appFilter = ""
    @State private var filteredSources: [LCDumpSourceTarget] = []
    @State private var isCreating = false
    @State private var creationError: String?

    init(
        fixedSource: LCDumpSourceTarget? = nil,
        autoDismissOnCreate: Bool = true,
        onDumpCreated: ((LCDumpManifest) -> Void)? = nil
    ) {
        self.fixedSource = fixedSource
        self.autoDismissOnCreate = autoDismissOnCreate
        self.onDumpCreated = onDumpCreated
    }

    private var activeSource: LCDumpSourceTarget? {
        if let fixedSource {
            return fixedSource
        }
        return installedSources.first { $0.id == selectedSourceId }
    }

    var body: some View {
        NavigationStack {
            List {
                if store.isDumping || isCreating {
                    Section {
                        LCDumpProgressBanner(progress: store.activeProgress)
                            .listRowInsets(EdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14))
                            .listRowBackground(Color.clear)
                    }
                }

                if let fixedSource {
                    LCDumpSelectedTargetSummarySection(target: fixedSource)
                } else {
                    LCDumpAppPickerSection(
                        sources: filteredSources,
                        selectedSourceId: selectedSourceId,
                        filterText: $appFilter,
                        onSelect: { selectedSourceId = $0 }
                    )
                }

                LCDumpProfilePickerSection(
                    selectedProfile: selectedProfile,
                    onSelect: { selectedProfile = $0 }
                )

                Section {
                    Button {
                        Task { await startDump() }
                    } label: {
                        HStack {
                            Spacer()
                            Label(
                                isCreating ? "Creating Dump…" : "Create Organized Dump",
                                systemImage: "archivebox.fill"
                            )
                            .font(.headline)
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(activeSource == nil || isCreating || store.isDumping)
                    .listRowBackground(Color.clear)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("New Binary Dump")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                        .disabled(isCreating)
                }
            }
            .alert("Dump Failed", item: $creationError) { _ in
                Button("lc.common.ok".loc, role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .task {
                if fixedSource == nil {
                    loadInstalledApps()
                }
            }
            .onChange(of: appFilter) { _, _ in
                recomputeFilteredSources()
            }
        }
    }

    private func loadInstalledApps() {
        let apps = DataManager.shared.model.apps
        var sources: [LCDumpSourceTarget] = []
        sources.reserveCapacity(apps.count)
        for app in apps {
            guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
                continue
            }
            let url = URL(fileURLWithPath: bundlePath, isDirectory: true)
            let name = app.appInfo.displayName() ?? app.displayName
            let bundleId = LCDumpDisplayHelpers.nonEmpty(app.appInfo.bundleIdentifier())
            let version = LCDumpDisplayHelpers.nonEmpty(app.appInfo.version())
            sources.append(LCDumpSourceTarget(
                sourceURL: url,
                displayName: name,
                bundleIdentifier: bundleId,
                version: version,
                rootURL: nil,
                needsSecurityScope: false
            ))
        }
        sources.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        installedSources = sources
        if selectedSourceId.isEmpty, let first = sources.first {
            selectedSourceId = first.id
        }
        recomputeFilteredSources()
    }

    private func recomputeFilteredSources() {
        let q = appFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            filteredSources = installedSources
            return
        }
        filteredSources = installedSources.filter { source in
            source.displayName.localizedCaseInsensitiveContains(q)
                || (source.bundleIdentifier?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    private func startDump() async {
        guard let target = activeSource else { return }
        isCreating = true
        defer { isCreating = false }
        do {
            let manifest = try await store.createDump(
                sourceURL: target.sourceURL,
                displayName: target.displayName,
                bundleIdentifier: target.bundleIdentifier,
                profile: selectedProfile,
                rootURL: target.rootURL,
                needsSecurityScope: target.needsSecurityScope,
                preservingNotesFrom: nil
            )
            if autoDismissOnCreate {
                dismiss()
            }
            onDumpCreated?(manifest)
        } catch {
            creationError = error.localizedDescription
        }
    }
}

private struct LCDumpSelectedTargetSummarySection: View {
    let target: LCDumpSourceTarget

    var body: some View {
        Section("Target App Bundle") {
            VStack(alignment: .leading, spacing: 4) {
                Text(target.displayName)
                    .font(.headline)
                if let bundleId = target.bundleIdentifier {
                    Text(bundleId)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                if let version = target.version {
                    Text("Version \(version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        }
    }
}

private struct LCDumpAppPickerSection: View {
    let sources: [LCDumpSourceTarget]
    let selectedSourceId: String
    @Binding var filterText: String
    let onSelect: (String) -> Void

    var body: some View {
        Section("Installed App") {
            TextField("Filter installed apps…", text: $filterText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            if sources.isEmpty {
                Text("No matching installed apps found in LiveContainer.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(sources) { source in
                    Button {
                        onSelect(source.id)
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(source.displayName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                if let bundleId = source.bundleIdentifier {
                                    Text(bundleId)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 8)
                            if let version = source.version {
                                Text(version)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Image(systemName: source.id == selectedSourceId ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(source.id == selectedSourceId ? Color.accentColor : Color.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    .accessibilityAddTraits(source.id == selectedSourceId ? .isSelected : [])
                }
            }
        }
    }
}

private struct LCDumpProfilePickerSection: View {
    let selectedProfile: LCDumpProfile
    let onSelect: (LCDumpProfile) -> Void

    var body: some View {
        Section("Dump Profile") {
            ForEach(LCDumpProfile.allCases) { profile in
                Button {
                    onSelect(profile)
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: icon(for: profile))
                            .font(.body)
                            .foregroundStyle(profile == selectedProfile ? Color.accentColor : Color.secondary)
                            .padding(.top, 2)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(profile.displayName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(profile.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 8)

                        Image(systemName: profile == selectedProfile ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(profile == selectedProfile ? Color.accentColor : Color.secondary)
                            .padding(.top, 2)
                            .accessibilityHidden(true)
                    }
                    .padding(.vertical, 2)
                }
                .accessibilityAddTraits(profile == selectedProfile ? .isSelected : [])
            }
        }
    }

    private func icon(for profile: LCDumpProfile) -> String {
        switch profile {
        case .quickTriage: return "bolt.fill"
        case .standard: return "doc.text.magnifyingglass"
        case .fullBundle: return "shippingbox.fill"
        }
    }
}

// MARK: - Compare Two Dumps Sheet

/// Modal comparison tool calling ``LCDumpStore/diffDumps(oldDumpId:newDumpId:)``.
struct LCDumpDiffSheet: View {
    let entries: [LCDumpIndexEntry]
    let initialOldDumpId: String?
    let initialNewDumpId: String?

    private let store = LCDumpStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var oldDumpId: String = ""
    @State private var newDumpId: String = ""
    @State private var diffSummary: LCDumpDiffSummary?
    @State private var isDiffing = false
    @State private var diffError: String?
    @State private var shareItem: LCDumpShareItem?
    @State private var copiedReport = false

    private var canCompare: Bool {
        !oldDumpId.isEmpty && !newDumpId.isEmpty && oldDumpId != newDumpId && !isDiffing
    }

    var body: some View {
        NavigationStack {
            List {
                LCDumpDiffSelectionSection(
                    entries: entries,
                    oldDumpId: $oldDumpId,
                    newDumpId: $newDumpId,
                    canCompare: canCompare,
                    isDiffing: isDiffing,
                    onSwap: {
                        let previousOld = oldDumpId
                        oldDumpId = newDumpId
                        newDumpId = previousOld
                    },
                    onCompare: {
                        Task { await runDiff() }
                    }
                )

                if isDiffing {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Comparing ObjC classes, Swift types, entitlements, and linked libraries…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if let diffSummary {
                    LCDumpDiffResultSection(
                        diff: diffSummary,
                        copiedReport: copiedReport,
                        onCopyMarkdown: {
                            UIPasteboard.general.string = diffSummary.markdownReport
                            copiedReport = true
                        },
                        onShareMarkdown: {
                            Task { await shareDiffReport(diffSummary) }
                        }
                    )
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Compare Dumps")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $shareItem) { item in
                ActivityViewController(activityItems: [item.url])
            }
            .alert("Comparison Failed", item: $diffError) { _ in
                Button("lc.common.ok".loc, role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .task {
                configureInitialSelection()
            }
            .task(id: copiedReport) {
                guard copiedReport else { return }
                try? await Task.sleep(for: .seconds(1.5))
                copiedReport = false
            }
        }
    }

    private func configureInitialSelection() {
        guard oldDumpId.isEmpty && newDumpId.isEmpty else { return }
        if let initialNewDumpId {
            newDumpId = initialNewDumpId
        } else if let first = entries.first {
            newDumpId = first.dumpId
        }

        if let initialOldDumpId {
            oldDumpId = initialOldDumpId
        } else if let second = entries.first(where: { $0.dumpId != newDumpId }) {
            oldDumpId = second.dumpId
        }

        if canCompare && (initialOldDumpId != nil || initialNewDumpId != nil) {
            Task { await runDiff() }
        }
    }

    private func runDiff() async {
        guard canCompare else { return }
        isDiffing = true
        defer { isDiffing = false }
        do {
            diffSummary = try await store.diffDumps(oldDumpId: oldDumpId, newDumpId: newDumpId)
        } catch {
            diffError = error.localizedDescription
        }
    }

    private func shareDiffReport(_ diff: LCDumpDiffSummary) async {
        let report = diff.markdownReport
        let fileName = "DumpDiff-\(diff.oldDumpId.prefix(8))-vs-\(diff.newDumpId.prefix(8)).md"
        do {
            let url = try await lcRunOffMain { () throws -> URL in
                let dest = try lcExportArtifactFileURL(fileName: fileName)
                try report.write(to: dest, atomically: true, encoding: .utf8)
                return dest
            }
            shareItem = LCDumpShareItem(url: url)
        } catch {
            diffError = error.localizedDescription
        }
    }
}

private struct LCDumpDiffSelectionSection: View {
    let entries: [LCDumpIndexEntry]
    @Binding var oldDumpId: String
    @Binding var newDumpId: String
    let canCompare: Bool
    let isDiffing: Bool
    let onSwap: () -> Void
    let onCompare: () -> Void

    var body: some View {
        Section("Select Snapshots") {
            Picker("Base (Older)", selection: $oldDumpId) {
                ForEach(entries) { entry in
                    Text(label(for: entry)).tag(entry.dumpId)
                }
            }

            Picker("Target (Newer)", selection: $newDumpId) {
                ForEach(entries) { entry in
                    Text(label(for: entry)).tag(entry.dumpId)
                }
            }

            HStack(spacing: 10) {
                Button("Swap", systemImage: "arrow.up.arrow.down", action: onSwap)
                    .buttonStyle(.glass)
                    .disabled(isDiffing || entries.count < 2)

                Button("Compare", systemImage: "arrow.left.arrow.right", action: onCompare)
                    .buttonStyle(.glassProminent)
                    .disabled(!canCompare)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.vertical, 2)
        }
    }

    private func label(for entry: LCDumpIndexEntry) -> String {
        let version = LCDumpDisplayHelpers.versionBadge(
            version: LCDumpDisplayHelpers.nonEmpty(entry.version),
            build: LCDumpDisplayHelpers.nonEmpty(entry.build)
        )
        let date = LCDumpDisplayHelpers.formatDate(entry.createdAt)
        if let version {
            return "\(entry.displayName) \(version) · \(date)"
        }
        return "\(entry.displayName) · \(date)"
    }
}

private struct LCDumpDiffResultSection: View {
    let diff: LCDumpDiffSummary
    let copiedReport: Bool
    let onCopyMarkdown: () -> Void
    let onShareMarkdown: () -> Void

    var body: some View {
        Section("Delta Summary") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    LCDumpBadgePill(
                        "ObjC +\(diff.addedObjCClasses.count) / -\(diff.removedObjCClasses.count)",
                        tint: .orange
                    )
                    LCDumpBadgePill(
                        "Swift +\(diff.addedSwiftTypes.count) / -\(diff.removedSwiftTypes.count)",
                        tint: .pink
                    )
                    LCDumpBadgePill(
                        "Entitlements +\(diff.addedEntitlements.count) / -\(diff.removedEntitlements.count)",
                        tint: .purple
                    )
                    LCDumpBadgePill(
                        "Dylibs +\(diff.addedDylibs.count) / -\(diff.removedDylibs.count)",
                        tint: .blue
                    )
                }
                .padding(.vertical, 2)
            }

            LCDumpDiffCategoryDisclosure(
                title: "ObjC Classes",
                added: diff.addedObjCClasses,
                removed: diff.removedObjCClasses
            )
            LCDumpDiffCategoryDisclosure(
                title: "Swift Types",
                added: diff.addedSwiftTypes,
                removed: diff.removedSwiftTypes
            )
            LCDumpDiffCategoryDisclosure(
                title: "Entitlements",
                added: diff.addedEntitlements,
                removed: diff.removedEntitlements
            )
            LCDumpDiffCategoryDisclosure(
                title: "Linked Dylibs",
                added: diff.addedDylibs,
                removed: diff.removedDylibs
            )
        }

        Section("Markdown Diff Report") {
            HStack(spacing: 10) {
                Button {
                    onCopyMarkdown()
                } label: {
                    Label(copiedReport ? "Copied" : "Copy Report", systemImage: copiedReport ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.glass)

                Button("Share .md", systemImage: "square.and.arrow.up", action: onShareMarkdown)
                    .buttonStyle(.glass)
            }

            ScrollView(.horizontal, showsIndicators: true) {
                Text(diff.markdownReport)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 4)
            }
            .environment(\.layoutDirection, .leftToRight)
        }
    }
}

private struct LCDumpDiffCategoryDisclosure: View {
    let title: String
    let added: [String]
    let removed: [String]

    var body: some View {
        DisclosureGroup("\(title) (+\(added.count) / -\(removed.count))") {
            if added.isEmpty && removed.isEmpty {
                Text("No changes detected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(added.prefix(100)), id: \.self) { item in
                    HStack(spacing: 6) {
                        Text("+")
                            .font(.caption.monospaced().bold())
                            .foregroundStyle(.green)
                        Text(item)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                if added.count > 100 {
                    Text("…and \(added.count - 100) more added")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(removed.prefix(100)), id: \.self) { item in
                    HStack(spacing: 6) {
                        Text("-")
                            .font(.caption.monospaced().bold())
                            .foregroundStyle(.red)
                        Text(item)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                if removed.count > 100 {
                    Text("…and \(removed.count - 100) more removed")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
