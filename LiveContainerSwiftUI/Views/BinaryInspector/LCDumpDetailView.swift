//
//  LCDumpDetailView.swift
//  LiveContainerSwiftUI
//
//  Detailed Reverse-Engineering Dump Workspace: Summary & actions (Export ZIP,
//  File Explorer, Re-dump keeping notes, Compare, Delete), debounced FTS5
//  Search, virtualized ObjC/Swift Headers browser, Metadata & Categorized
//  Strings readers, and persistent Markdown Notes notebook.
//

import SwiftUI
import UIKit

// MARK: - Detail Tabs & Supporting Models

/// Primary tabs inside ``LCDumpDetailView``.
enum LCDumpDetailTab: String, CaseIterable, Identifiable, Sendable {
    case summary = "Summary"
    case search = "Search"
    case headers = "Headers"
    case metadata = "Metadata"
    case notes = "Notes"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .summary: return "doc.richtext"
        case .search: return "magnifyingglass"
        case .headers: return "chevron.left.forwardslash.chevron.right"
        case .metadata: return "list.bullet.rectangle"
        case .notes: return "note.text"
        }
    }
}

private enum LCDumpHeaderKindFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case objc = "ObjC"
    case swift = "Swift"

    var id: String { rawValue }
}

private enum LCDumpNoteFile: String, CaseIterable, Identifiable, Sendable {
    case findings = "findings.md"
    case readme = "README.md"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .findings: return "Findings"
        case .readme: return "README"
        }
    }
}

private struct LCDumpPendingNoteDraft: Equatable {
    let dumpId: String
    let fileName: String
    let content: String
}

private struct LCDumpFileReaderRequest: Identifiable, Sendable {
    var id: String { "\(dumpId)::\(relativePath)" }
    let dumpId: String
    let title: String
    let relativePath: String
}

private struct LCDumpMetadataFileEntry: Identifiable, Sendable {
    var id: String { relativePath }
    let title: String
    let subtitle: String
    let relativePath: String
    let systemImage: String
    let exists: Bool
    let sizeBytes: Int64?
}

private struct LCDumpMetadataSectionGroup: Identifiable, Sendable {
    let id: String
    let title: String
    let entries: [LCDumpMetadataFileEntry]
}

// MARK: - Main Dump Detail View

/// Full-featured workspace for inspecting a single saved organized binary dump.
struct LCDumpDetailView: View {
    let dumpId: String
    let initialTitle: String
    let showsDoneButton: Bool
    let onAskAgent: ((String) -> Void)?

    private let store = LCDumpStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var overrideDumpId: String?
    @State private var activeTab: LCDumpDetailTab = .summary
    @State private var selectedTargetSlug: String = ""

    @State private var manifest: LCDumpManifest?
    @State private var summaryMarkdown: String = ""
    @State private var isLoadingManifest = true
    @State private var loadError: String?
    @State private var isDumpRemoved = false
    @State private var hasObservedEntryInStore = false

    @State private var excludeCachesOnExport = true
    @State private var isExportingZip = false
    @State private var isRedumping = false
    @State private var isDeleting = false
    @State private var pendingNoteDraft: LCDumpPendingNoteDraft?
    @State private var shareItem: LCDumpShareItem?
    @State private var fileReaderRequest: LCDumpFileReaderRequest?
    @State private var showDiffSheet = false
    @State private var showDeleteConfirmation = false
    @State private var actionError: String?
    @State private var toastMessage: String?

    init(
        dumpId: String,
        initialTitle: String,
        showsDoneButton: Bool = false,
        onAskAgent: ((String) -> Void)? = nil
    ) {
        self.dumpId = dumpId
        self.initialTitle = initialTitle
        self.showsDoneButton = showsDoneButton
        self.onAskAgent = onAskAgent
    }

    private var currentDumpId: String {
        overrideDumpId ?? dumpId
    }

    private var navigationTitleText: String {
        manifest?.displayName ?? initialTitle
    }

    private var storeDumpIds: [String] {
        store.entries.map(\.dumpId)
    }

    private func askAgentAboutDumpPrompt() -> String {
        let name = manifest?.displayName ?? initialTitle
        let bundlePart = LCDumpDisplayHelpers.nonEmpty(manifest?.bundleIdentifier).map { " (`\($0)`)" } ?? ""
        return "Analyze organized binary dump `\(currentDumpId)` for \(name)\(bundlePart). Inspect its manifest, entitlements, ObjC/Swift surface, linked dylibs, and notable security or compatibility findings."
    }

    private func showToast(_ message: String) {
        withAnimation(.snappy(duration: 0.25)) {
            toastMessage = message
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !isDumpRemoved {
                LCDumpDetailTabBar(activeTab: $activeTab)
            }

            if store.isDumping || isRedumping {
                LCDumpProgressBanner(
                    progress: store.activeProgress,
                    compact: true,
                    onCancel: isRedumping ? { store.cancelActiveDump() } : nil
                )
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }

            if isDumpRemoved {
                ContentUnavailableView {
                    Label("Dump Removed", systemImage: "trash.slash")
                } description: {
                    Text("This binary dump is no longer available on disk.")
                } actions: {
                    Button("Close") { dismiss() }
                        .buttonStyle(.glassProminent)
                        .controlSize(.regular)
                        .buttonBorderShape(.capsule)
                        .fixedSize()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isLoadingManifest && manifest == nil {
                ProgressView("Loading binary dump…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loadError, manifest == nil {
                ContentUnavailableView {
                    Label("Unable to Load Dump", systemImage: "exclamationmark.octagon")
                } description: {
                    Text(loadError)
                } actions: {
                    Button("Retry") {
                        Task { await loadDumpData() }
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.regular)
                    .buttonBorderShape(.capsule)
                    .fixedSize()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let manifest {
                switch activeTab {
                case .summary:
                    LCDumpSummaryTabView(
                        dumpId: currentDumpId,
                        manifest: manifest,
                        summaryMarkdown: summaryMarkdown,
                        dumpDirectoryURL: store.dumpDirectoryURL(for: currentDumpId),
                        excludeCachesOnExport: $excludeCachesOnExport,
                        isExportingZip: isExportingZip,
                        isRedumping: isRedumping || store.isDumping,
                        isDeleting: isDeleting,
                        canCompare: store.entries.count >= 2,
                        onAskAgent: onAskAgent.map { callback in
                            { callback(askAgentAboutDumpPrompt()) }
                        },
                        onExportZip: {
                            Task { await exportZip() }
                        },
                        onRedump: { profile in
                            Task { await redumpKeepingNotes(manifest: manifest, profile: profile) }
                        },
                        onCompare: {
                            showDiffSheet = true
                        },
                        onRequestDelete: {
                            showDeleteConfirmation = true
                        },
                        onOpenSummaryFile: {
                            fileReaderRequest = LCDumpFileReaderRequest(
                                dumpId: currentDumpId,
                                title: "SUMMARY.md",
                                relativePath: "SUMMARY.md"
                            )
                        },
                        onJumpToTargetHeaders: { slug in
                            selectedTargetSlug = slug
                            activeTab = .headers
                        },
                        onJumpToTargetMetadata: { slug in
                            selectedTargetSlug = slug
                            activeTab = .metadata
                        },
                        onCopyFeedback: { label in
                            showToast("Copied \(label)")
                        }
                    )
                case .search:
                    LCDumpSearchTabView(
                        dumpId: currentDumpId,
                        targets: manifest.targets,
                        onOpenFile: { title, relativePath in
                            fileReaderRequest = LCDumpFileReaderRequest(
                                dumpId: currentDumpId,
                                title: title,
                                relativePath: relativePath
                            )
                        },
                        onCopiedHit: { title in
                            showToast("Copied \(title)")
                        }
                    )
                case .headers:
                    LCDumpHeadersTabView(
                        dumpId: currentDumpId,
                        targets: manifest.targets,
                        selectedTargetSlug: $selectedTargetSlug,
                        onOpenHeader: { title, relativePath in
                            fileReaderRequest = LCDumpFileReaderRequest(
                                dumpId: currentDumpId,
                                title: title,
                                relativePath: relativePath
                            )
                        }
                    )
                case .metadata:
                    LCDumpMetadataTabView(
                        dumpId: currentDumpId,
                        dumpDirectoryURL: store.dumpDirectoryURL(for: currentDumpId),
                        targets: manifest.targets,
                        selectedTargetSlug: $selectedTargetSlug,
                        onOpenFile: { title, relativePath in
                            fileReaderRequest = LCDumpFileReaderRequest(
                                dumpId: currentDumpId,
                                title: title,
                                relativePath: relativePath
                            )
                        }
                    )
                case .notes:
                    LCDumpNotesTabView(
                        dumpId: currentDumpId,
                        pendingNoteDraft: $pendingNoteDraft,
                        onSaved: { fileName in
                            showToast("Saved \(fileName)")
                        }
                    )
                }
            }
        }
        .navigationTitle(navigationTitleText)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDoneButton {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                if let onAskAgent, !isDumpRemoved, manifest != nil {
                    Button {
                        onAskAgent(askAgentAboutDumpPrompt())
                    } label: {
                        Image(systemName: "sparkles")
                    }
                    .accessibilityLabel("Ask Agent")
                    .accessibilityHint("Open AI Agent with this binary dump")
                }

                if isExportingZip || isDeleting {
                    ProgressView()
                        .accessibilityLabel(isDeleting ? "Deleting dump" : "Exporting ZIP archive")
                } else if !isDumpRemoved, let manifest {
                    Menu {
                        if let onAskAgent {
                            Button("Ask Agent to Analyze", systemImage: "sparkles") {
                                onAskAgent(askAgentAboutDumpPrompt())
                            }
                            Divider()
                        }

                        Button("Export ZIP Archive", systemImage: "doc.zipper") {
                            Task { await exportZip() }
                        }

                        if store.entries.count >= 2 {
                            Button("Compare With…", systemImage: "arrow.left.arrow.right") {
                                showDiffSheet = true
                            }
                        }

                        Menu("Re-dump Keeping Notes", systemImage: "arrow.clockwise.circle") {
                            ForEach(LCDumpProfile.allCases) { profile in
                                Button(profile.displayName) {
                                    Task { await redumpKeepingNotes(manifest: manifest, profile: profile) }
                                }
                            }
                        }
                        .disabled(isRedumping || store.isDumping)

                        Divider()

                        Button("Delete Dump", systemImage: "trash", role: .destructive) {
                            showDeleteConfirmation = true
                        }
                        .disabled(isDeleting)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Dump Actions")
                }
            }
        }
        .sheet(item: $fileReaderRequest) { request in
            LCDumpFileReaderSheet(
                dumpId: request.dumpId,
                title: request.title,
                relativePath: request.relativePath,
                onAskAgent: onAskAgent
            )
        }
        .sheet(item: $shareItem) { item in
            ActivityViewController(activityItems: [item.url])
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showDiffSheet) {
            let currentEntry = store.entries.first(where: { $0.dumpId == currentDumpId })
            let currentBundleId = LCDumpDisplayHelpers.nonEmpty(manifest?.bundleIdentifier)
            let otherEntry = store.entries.first { candidate in
                candidate.dumpId != currentDumpId
                    && currentBundleId != nil
                    && LCDumpDisplayHelpers.nonEmpty(candidate.bundleIdentifier) == currentBundleId
            } ?? store.entries.first(where: { $0.dumpId != currentDumpId })

            let currentTime = currentEntry.map { LCDumpDisplayHelpers.sortTimestamp($0.createdAt) }
                ?? manifest.map { LCDumpDisplayHelpers.sortTimestamp($0.createdAt) }
                ?? 0
            let otherTime = otherEntry.map { LCDumpDisplayHelpers.sortTimestamp($0.createdAt) } ?? 0
            let orderedOldId: String? = (otherEntry != nil && currentTime < otherTime) ? currentDumpId : otherEntry?.dumpId
            let orderedNewId: String? = (otherEntry != nil && currentTime < otherTime) ? otherEntry?.dumpId : currentDumpId

            LCDumpDiffSheet(
                entries: store.entries,
                initialOldDumpId: orderedOldId,
                initialNewDumpId: orderedNewId
            )
        }
        .confirmationDialog("Delete This Dump?", isPresented: $showDeleteConfirmation, titleVisibility: .visible) {
            Button("Delete \"\(navigationTitleText)\"", role: .destructive) {
                Task { await deleteCurrentDump() }
            }
            .disabled(isDeleting)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All extracted headers, metadata, search indexes, and notes for this dump will be permanently removed.")
        }
        .alert("Operation Failed", item: $actionError) { _ in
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
        .task(id: currentDumpId) {
            isDumpRemoved = false
            hasObservedEntryInStore = store.entries.contains(where: { $0.dumpId == currentDumpId })
            await loadDumpData()
        }
        .onChange(of: storeDumpIds) { _, ids in
            if ids.contains(currentDumpId) {
                hasObservedEntryInStore = true
                if isDumpRemoved {
                    isDumpRemoved = false
                }
            } else if hasObservedEntryInStore {
                isDumpRemoved = true
            }
        }
        .task(id: toastMessage) {
            guard toastMessage != nil else { return }
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.25)) {
                toastMessage = nil
            }
        }
    }

    // MARK: - Data & Action Handlers

    private func loadDumpData() async {
        isLoadingManifest = true
        loadError = nil
        defer { isLoadingManifest = false }

        do {
            async let loadedManifest = store.loadManifest(dumpId: currentDumpId)
            async let loadedSummary = try? store.loadSummaryMarkdown(dumpId: currentDumpId)
            let resolvedManifest = try await loadedManifest
            let resolvedSummary = await loadedSummary ?? ""

            guard !Task.isCancelled else { return }
            manifest = resolvedManifest
            summaryMarkdown = resolvedSummary
            if store.entries.contains(where: { $0.dumpId == currentDumpId }) {
                hasObservedEntryInStore = true
            }
            if selectedTargetSlug.isEmpty || !resolvedManifest.targets.contains(where: { $0.slug == selectedTargetSlug }) {
                selectedTargetSlug = resolvedManifest.targets.first?.slug ?? ""
            }
        } catch {
            guard !Task.isCancelled else { return }
            if case LCDumpStoreError.dumpNotFound = error {
                isDumpRemoved = true
            } else {
                loadError = error.localizedDescription
            }
        }
    }

    private func exportZip() async {
        isExportingZip = true
        defer { isExportingZip = false }
        do {
            let zipURL = try await store.exportDumpZip(
                dumpId: currentDumpId,
                excludeCaches: excludeCachesOnExport
            )
            shareItem = LCDumpShareItem(url: zipURL)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func redumpKeepingNotes(manifest: LCDumpManifest, profile: LCDumpProfile) async {
        guard let sourceURL = resolveSourceURL(for: manifest) else {
            actionError = "Could not locate the original app bundle or binary on disk to re-dump."
            return
        }

        // Flush any unsaved note edits before copying `notes/` into the new dump snapshot.
        if let pending = pendingNoteDraft, pending.dumpId == currentDumpId {
            do {
                try await store.saveNote(
                    dumpId: pending.dumpId,
                    fileName: pending.fileName,
                    content: pending.content,
                    append: false
                )
                pendingNoteDraft = nil
            } catch {
                actionError = "Could not save pending note changes before re-dumping: \(error.localizedDescription)"
                return
            }
        }

        isRedumping = true
        defer { isRedumping = false }
        do {
            let newManifest = try await store.createDump(
                sourceURL: sourceURL,
                displayName: manifest.displayName,
                bundleIdentifier: LCDumpDisplayHelpers.nonEmpty(manifest.bundleIdentifier),
                profile: profile,
                rootURL: nil,
                needsSecurityScope: false,
                preservingNotesFrom: currentDumpId
            )
            overrideDumpId = newManifest.dumpId
            showToast("Re-dumped with notes preserved")
        } catch is CancellationError {
            return
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func deleteCurrentDump() async {
        guard !isDeleting else { return }
        isDeleting = true
        defer { isDeleting = false }
        do {
            try await store.deleteDump(dumpId: currentDumpId)
            isDumpRemoved = true
            dismiss()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func resolveSourceURL(for manifest: LCDumpManifest) -> URL? {
        let fm = FileManager.default
        let sourceRel = LCDumpDisplayHelpers.nonEmpty(manifest.sourceRelativePath)
        let targetBundleId = LCDumpDisplayHelpers.nonEmpty(manifest.bundleIdentifier)

        let allInstalled = DataManager.shared.model.apps
            + DataManager.shared.model.arm32EmuApps
            + DataManager.shared.model.hiddenApps

        if let sourceRel,
           let matched = allInstalled.first(where: { $0.appInfo.relativeBundlePath == sourceRel }),
           let bundlePath = matched.appInfo.bundlePath(),
           fm.fileExists(atPath: bundlePath) {
            return URL(fileURLWithPath: bundlePath, isDirectory: true)
        }

        if let targetBundleId,
           let matched = allInstalled.first(where: { $0.appInfo.bundleIdentifier() == targetBundleId }),
           let bundlePath = matched.appInfo.bundlePath(),
           fm.fileExists(atPath: bundlePath) {
            return URL(fileURLWithPath: bundlePath, isDirectory: true)
        }

        if let sourceRel {
            if sourceRel.hasPrefix("/"), fm.fileExists(atPath: sourceRel) {
                return URL(fileURLWithPath: sourceRel)
            }
            let baseCandidates = [
                LCPath.docPath,
                LCPath.bundlePath,
                LCPath.lcGroupDocPath,
                LCPath.lcGroupBundlePath,
                LCPath.modulePath,
                LCPath.lcGroupModulePath
            ]
            for base in baseCandidates {
                let candidate = base.appendingPathComponent(sourceRel)
                if fm.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
        }

        return nil
    }
}

// MARK: - Top Tab Bar

private struct LCDumpDetailTabBar: View {
    @Binding var activeTab: LCDumpDetailTab

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(LCDumpDetailTab.allCases) { tab in
                        let isSelected = activeTab == tab
                        if isSelected {
                            Button {
                                activeTab = tab
                            } label: {
                                Label(tab.rawValue, systemImage: tab.systemImage)
                                    .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.glassProminent)
                            .controlSize(.small)
                            .fixedSize()
                            .accessibilityAddTraits(.isSelected)
                        } else {
                            Button {
                                activeTab = tab
                            } label: {
                                Label(tab.rawValue, systemImage: tab.systemImage)
                                    .font(.subheadline.weight(.medium))
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .fixedSize()
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }
}

// MARK: - Tab 1: Summary

private struct LCDumpSummaryTabView: View {
    let dumpId: String
    let manifest: LCDumpManifest
    let summaryMarkdown: String
    let dumpDirectoryURL: URL
    @Binding var excludeCachesOnExport: Bool
    let isExportingZip: Bool
    let isRedumping: Bool
    let isDeleting: Bool
    let canCompare: Bool
    let onAskAgent: (() -> Void)?
    let onExportZip: () -> Void
    let onRedump: (LCDumpProfile) -> Void
    let onCompare: () -> Void
    let onRequestDelete: () -> Void
    let onOpenSummaryFile: () -> Void
    let onJumpToTargetHeaders: (String) -> Void
    let onJumpToTargetMetadata: (String) -> Void
    let onCopyFeedback: (String) -> Void

    var body: some View {
        List {
            LCDumpSummaryOverviewSection(
                displayName: manifest.displayName,
                bundleIdentifier: LCDumpDisplayHelpers.nonEmpty(manifest.bundleIdentifier),
                versionSummary: LCDumpDisplayHelpers.versionBadge(
                    version: LCDumpDisplayHelpers.nonEmpty(manifest.version),
                    build: LCDumpDisplayHelpers.nonEmpty(manifest.build)
                ),
                profileName: LCDumpDisplayHelpers.profileName(manifest.profile),
                createdAtText: LCDumpDisplayHelpers.formatDate(manifest.createdAt),
                storage: manifest.storage,
                targetCount: manifest.targetCount,
                encryptedTargets: LCDumpDisplayHelpers.countOf(manifest.encryptedTargets),
                compatibilityIssues: LCDumpDisplayHelpers.countOf(manifest.compatibilityIssues),
                compatibilityWarnings: LCDumpDisplayHelpers.countOf(manifest.compatibilityWarnings),
                totalObjCClasses: manifest.totalObjCClasses,
                totalObjCProtocols: manifest.totalObjCProtocols,
                totalObjCCategories: manifest.totalObjCCategories,
                totalSwiftTypes: manifest.totalSwiftTypes,
                totalSymbols: manifest.totalSymbols,
                totalStrings: manifest.totalStrings,
                onAskAgent: onAskAgent
            )

            LCDumpSummaryActionsSection(
                dumpTitle: manifest.displayName,
                dumpDirectoryURL: dumpDirectoryURL,
                prunableCacheBytes: Int64(clamping: manifest.storage.prunableCacheBytes),
                excludeCachesOnExport: $excludeCachesOnExport,
                isExportingZip: isExportingZip,
                isRedumping: isRedumping,
                isDeleting: isDeleting,
                canCompare: canCompare,
                onAskAgent: onAskAgent,
                onExportZip: onExportZip,
                onRedump: onRedump,
                onCompare: onCompare,
                onRequestDelete: onRequestDelete
            )

            let entitlements = LCDumpDisplayHelpers.stringsOf(manifest.highlightEntitlements)
            if !entitlements.isEmpty {
                LCDumpHighlightEntitlementsSection(
                    entitlements: entitlements,
                    onCopy: { ent in
                        UIPasteboard.general.string = ent
                        onCopyFeedback("Entitlement")
                    }
                )
            }

            if !manifest.targets.isEmpty {
                LCDumpTargetsSection(
                    targets: manifest.targets,
                    onOpenHeaders: onJumpToTargetHeaders,
                    onOpenMetadata: onJumpToTargetMetadata,
                    onCopyUUID: { uuid in
                        UIPasteboard.general.string = uuid
                        onCopyFeedback("UUID")
                    }
                )
            }

            LCDumpSummaryMarkdownSection(
                markdown: summaryMarkdown,
                onCopy: {
                    UIPasteboard.general.string = summaryMarkdown
                    onCopyFeedback("SUMMARY.md")
                },
                onOpenFullReader: onOpenSummaryFile
            )
        }
        .listStyle(.insetGrouped)
    }
}

private struct LCDumpSummaryOverviewSection: View {
    let displayName: String
    let bundleIdentifier: String?
    let versionSummary: String?
    let profileName: String
    let createdAtText: String
    let storage: LCDumpStorageStats
    let targetCount: Int
    let encryptedTargets: Int
    let compatibilityIssues: Int
    let compatibilityWarnings: Int
    let totalObjCClasses: Int
    let totalObjCProtocols: Int
    let totalObjCCategories: Int
    let totalSwiftTypes: Int
    let totalSymbols: Int
    let totalStrings: Int
    let onAskAgent: (() -> Void)?

    var body: some View {
        Section("Overview & Disk Usage") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(displayName)
                            .font(.headline)
                        if let bundleIdentifier {
                            Text(bundleIdentifier)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }

                    if let onAskAgent {
                        Spacer(minLength: 8)
                        Button("Ask Agent", systemImage: "sparkles", action: onAskAgent)
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .buttonBorderShape(.capsule)
                            .fixedSize()
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        if let versionSummary {
                            LCDumpBadgePill(versionSummary, tint: .blue)
                        }
                        LCDumpBadgePill(profileName, tint: .indigo)
                        LCDumpBadgePill(
                            targetCount == 1 ? "1 Target" : "\(targetCount) Targets",
                            tint: .teal
                        )
                        if encryptedTargets > 0 {
                            LCDumpBadgePill(
                                "\(encryptedTargets) Encrypted",
                                systemImage: "lock.fill",
                                tint: .orange
                            )
                        }
                        if compatibilityIssues > 0 {
                            LCDumpBadgePill(
                                compatibilityIssues == 1 ? "1 Issue" : "\(compatibilityIssues) Issues",
                                systemImage: "xmark.octagon.fill",
                                tint: .red
                            )
                        } else if compatibilityWarnings > 0 {
                            LCDumpBadgePill(
                                compatibilityWarnings == 1 ? "1 Warning" : "\(compatibilityWarnings) Warnings",
                                systemImage: "exclamationmark.triangle.fill",
                                tint: .orange
                            )
                        } else {
                            LCDumpBadgePill("Compatible", systemImage: "checkmark.seal.fill", tint: .green)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .padding(.vertical, 2)

            LabeledContent("Created", value: createdAtText)
            LabeledContent("Disk Footprint", value: LCDumpDisplayHelpers.formatBytes(storage.totalBytes))
            LabeledContent("Prunable Caches", value: LCDumpDisplayHelpers.formatBytes(storage.prunableCacheBytes))
            LabeledContent("Files Generated", value: "\(storage.fileCount)")
            LabeledContent("ObjC Runtime", value: "\(totalObjCClasses) cls · \(totalObjCProtocols) proto · \(totalObjCCategories) cat")
            LabeledContent("Swift Types", value: "\(totalSwiftTypes)")
            LabeledContent("Symbols / Strings", value: "\(LCDumpDisplayHelpers.formatCompactCount(totalSymbols)) sym · \(LCDumpDisplayHelpers.formatCompactCount(totalStrings)) str")
        }
    }
}

private struct LCDumpSummaryActionsSection: View {
    let dumpTitle: String
    let dumpDirectoryURL: URL
    let prunableCacheBytes: Int64
    @Binding var excludeCachesOnExport: Bool
    let isExportingZip: Bool
    let isRedumping: Bool
    let isDeleting: Bool
    let canCompare: Bool
    let onAskAgent: (() -> Void)?
    let onExportZip: () -> Void
    let onRedump: (LCDumpProfile) -> Void
    let onCompare: () -> Void
    let onRequestDelete: () -> Void

    var body: some View {
        Section("Actions") {
            if let onAskAgent {
                Button(action: onAskAgent) {
                    Label("Ask Agent to Analyze Dump", systemImage: "sparkles")
                }
            }

            Toggle(isOn: $excludeCachesOnExport) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Exclude Search & String Caches")
                    if prunableCacheBytes > 0 {
                        Text("Saves ~\(LCDumpDisplayHelpers.formatBytes(prunableCacheBytes)) in exported ZIP")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Button(action: onExportZip) {
                Label(
                    isExportingZip ? "Building ZIP Archive…" : "Export Dump ZIP",
                    systemImage: "doc.zipper"
                )
            }
            .disabled(isExportingZip)

            NavigationLink {
                LCFileExplorerView(
                    root: LCFileExplorerRoot(
                        title: dumpTitle,
                        rootURL: dumpDirectoryURL,
                        isReadOnly: false
                    )
                )
            } label: {
                Label("Browse Dump Files", systemImage: "folder.fill")
            }

            Menu {
                ForEach(LCDumpProfile.allCases) { profile in
                    Button {
                        onRedump(profile)
                    } label: {
                        Text("\(profile.displayName) — \(profile.subtitle)")
                    }
                }
            } label: {
                Label(
                    isRedumping ? "Re-dumping…" : "Re-dump Keeping Notes",
                    systemImage: "arrow.clockwise.circle"
                )
            }
            .disabled(isRedumping)

            Button(action: onCompare) {
                Label("Compare With Another Dump…", systemImage: "arrow.left.arrow.right")
            }
            .disabled(!canCompare)

            Button(role: .destructive, action: onRequestDelete) {
                Label(isDeleting ? "Deleting Dump…" : "Delete Dump", systemImage: "trash")
            }
            .disabled(isDeleting)
        }
    }
}

private struct LCDumpHighlightEntitlementsSection: View {
    let entitlements: [String]
    let onCopy: (String) -> Void

    var body: some View {
        Section("Highlight Entitlements (\(entitlements.count))") {
            ForEach(entitlements, id: \.self) { entitlement in
                Button {
                    onCopy(entitlement)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "key.fill")
                            .font(.caption)
                            .foregroundStyle(.purple)
                            .accessibilityHidden(true)
                        Text(entitlement)
                            .font(.caption.monospaced())
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        Image(systemName: "doc.on.doc")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityHint("Copies entitlement to clipboard")
            }
        }
    }
}

private struct LCDumpTargetsSection: View {
    let targets: [LCDumpTargetManifest]
    let onOpenHeaders: (String) -> Void
    let onOpenMetadata: (String) -> Void
    let onCopyUUID: (String) -> Void

    var body: some View {
        Section("Mach-O Targets (\(targets.count))") {
            ForEach(targets) { target in
                LCDumpTargetCardRow(
                    slug: target.slug,
                    displayName: target.displayName,
                    kindLabel: LCDumpDisplayHelpers.kindText(target.kind),
                    relativeBinaryPath: target.relativeBinaryPath,
                    architecture: LCDumpDisplayHelpers.nonEmpty(target.architecture),
                    availableSlices: target.availableSlices,
                    uuid: LCDumpDisplayHelpers.nonEmpty(target.uuid),
                    formattedSize: LCDumpDisplayHelpers.formatBytes(target.binarySizeBytes),
                    isEncrypted: target.isEncrypted,
                    minOS: LCDumpDisplayHelpers.nonEmpty(target.minOS),
                    sdk: LCDumpDisplayHelpers.nonEmpty(target.sdk),
                    counts: target.counts,
                    hasObjCHeaders: target.hasObjCHeaders,
                    hasSwiftFiles: target.hasSwiftFiles,
                    onOpenHeaders: { onOpenHeaders(target.slug) },
                    onOpenMetadata: { onOpenMetadata(target.slug) },
                    onCopyUUID: onCopyUUID
                )
            }
        }
    }
}

private struct LCDumpTargetCardRow: View {
    let slug: String
    let displayName: String
    let kindLabel: String
    let relativeBinaryPath: String
    let architecture: String?
    let availableSlices: [String]
    let uuid: String?
    let formattedSize: String
    let isEncrypted: Bool
    let minOS: String?
    let sdk: String?
    let counts: LCDumpTargetCounts
    let hasObjCHeaders: Bool
    let hasSwiftFiles: Bool
    let onOpenHeaders: () -> Void
    let onOpenMetadata: () -> Void
    let onCopyUUID: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(displayName)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 4)
                Text(formattedSize)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Text(relativeBinaryPath)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    LCDumpBadgePill(kindLabel, tint: .indigo)
                    if let architecture {
                        LCDumpBadgePill(architecture, tint: .blue)
                    }
                    if availableSlices.count > 1 {
                        LCDumpBadgePill(availableSlices.joined(separator: "+"), tint: .cyan)
                    }
                    if isEncrypted {
                        LCDumpBadgePill("Encrypted", systemImage: "lock.fill", tint: .orange)
                    }
                    if let minOS {
                        LCDumpBadgePill("Min iOS \(minOS)", tint: .secondary)
                    }
                    if let sdk {
                        LCDumpBadgePill("SDK \(sdk)", tint: .secondary)
                    }
                }
            }

            Text(countsLine)
                .font(.caption)
                .foregroundStyle(.secondary)

            if let uuid {
                Button {
                    onCopyUUID(uuid)
                } label: {
                    HStack(spacing: 4) {
                        Text("UUID:")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text(uuid)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Image(systemName: "doc.on.doc")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy UUID \(uuid)")
            }

            HStack(spacing: 8) {
                if hasObjCHeaders || hasSwiftFiles {
                    Button("Headers", systemImage: "chevron.left.forwardslash.chevron.right", action: onOpenHeaders)
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                }
                Button("Metadata", systemImage: "list.bullet.rectangle", action: onOpenMetadata)
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
            }
        }
        .padding(.vertical, 4)
    }

    private var countsLine: String {
        let totalSym = counts.functionStarts + counts.exports + counts.symtab
        return "\(counts.objcClasses) ObjC cls · \(counts.objcProtocols) proto · \(counts.objcCategories) cat · \(counts.swiftTypes) Swift · \(LCDumpDisplayHelpers.formatCompactCount(totalSym)) sym · \(LCDumpDisplayHelpers.formatCompactCount(counts.strings)) str"
    }
}

private struct LCDumpSummaryMarkdownSection: View {
    let markdown: String
    let onCopy: () -> Void
    let onOpenFullReader: () -> Void

    var body: some View {
        Section {
            if markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("SUMMARY.md is not available for this dump.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Button("Copy", systemImage: "doc.on.doc", action: onCopy)
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize()

                        Button("Full Reader", systemImage: "arrow.up.left.and.arrow.down.right", action: onOpenFullReader)
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize()
                    }

                    Text(markdown)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("SUMMARY.md")
        }
    }
}

// MARK: - Tab 2: FTS5 Search

private struct LCDumpSearchTabView: View {
    let dumpId: String
    let targets: [LCDumpTargetManifest]
    let onOpenFile: (String, String) -> Void
    let onCopiedHit: (String) -> Void

    private let store = LCDumpStore.shared
    private let pageSize = 50

    @State private var query = ""
    @State private var selectedScope: LCDumpSearchScope = .all
    @State private var targetFilterSlug: String = ""
    @State private var hits: [LCDumpSearchHit] = []
    @State private var isSearching = false
    @State private var isLoadingMore = false
    @State private var canLoadMore = false
    @State private var searchError: String?
    @State private var paginationError: String?
    @State private var hasExecutedQuery = false
    @State private var searchGeneration = 0

    private var searchTaskKey: String {
        "\(dumpId)|\(selectedScope.id)|\(targetFilterSlug)|\(query)"
    }

    var body: some View {
        VStack(spacing: 0) {
            LCDumpSearchControlsBar(
                query: $query,
                selectedScope: $selectedScope,
                targets: targets,
                targetFilterSlug: $targetFilterSlug,
                isSearching: isSearching
            )

            if let searchError {
                ContentUnavailableView(
                    "Search Failed",
                    systemImage: "exclamationmark.triangle",
                    description: Text(searchError)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView(
                    "Full-Text Dump Search",
                    systemImage: "magnifyingglass",
                    description: Text("Search across ObjC classes, selectors, Swift types, symbols, strings, entitlements, and linked dylibs using FTS5.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isSearching && hits.isEmpty {
                ProgressView("Searching index…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if hasExecutedQuery && hits.isEmpty {
                ContentUnavailableView.search(text: query)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    Section {
                        ForEach(hits) { hit in
                            LCDumpSearchHitRow(
                                scopeLabel: LCDumpDisplayHelpers.scopeName(hit.scope),
                                title: hit.title,
                                subtitle: LCDumpDisplayHelpers.nonEmpty(hit.subtitle),
                                targetSlug: LCDumpDisplayHelpers.nonEmpty(hit.targetSlug),
                                relativeFilePath: hit.relativeFilePath,
                                onActivate: {
                                    if let path = hit.relativeFilePath, !path.isEmpty {
                                        onOpenFile(hit.title, path)
                                    } else {
                                        UIPasteboard.general.string = hit.title
                                        onCopiedHit(hit.title)
                                    }
                                },
                                onCopy: {
                                    UIPasteboard.general.string = hit.title
                                    onCopiedHit(hit.title)
                                }
                            )
                        }

                        if let paginationError {
                            VStack(alignment: .leading, spacing: 6) {
                                Label(paginationError, systemImage: "exclamationmark.triangle")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                Button("Retry Loading More") {
                                    Task { await loadMoreHits() }
                                }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .fixedSize()
                                .disabled(isLoadingMore)
                            }
                            .padding(.vertical, 2)
                        } else if canLoadMore {
                            Button {
                                Task { await loadMoreHits() }
                            } label: {
                                HStack {
                                    Spacer()
                                    if isLoadingMore {
                                        ProgressView()
                                    } else {
                                        Text("Load More Results")
                                            .font(.subheadline.weight(.semibold))
                                    }
                                    Spacer()
                                }
                            }
                            .disabled(isLoadingMore)
                        }
                    } header: {
                        Text("\(hits.count)\(canLoadMore ? "+" : "") Results")
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .onChange(of: dumpId) { _, _ in
            targetFilterSlug = ""
            paginationError = nil
            searchGeneration += 1
        }
        .onChange(of: targets.map(\.slug)) { _, slugs in
            if !targetFilterSlug.isEmpty && !slugs.contains(targetFilterSlug) {
                targetFilterSlug = ""
            }
        }
        .task(id: searchTaskKey) {
            await runDebouncedSearch()
        }
    }

    private func runDebouncedSearch() async {
        searchGeneration += 1
        let generation = searchGeneration
        paginationError = nil
        isLoadingMore = false

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            hits = []
            searchError = nil
            canLoadMore = false
            hasExecutedQuery = false
            isSearching = false
            return
        }

        isSearching = true
        searchError = nil
        do {
            try await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, generation == searchGeneration else { return }
            let scope = selectedScope
            let slug = targetFilterSlug.isEmpty ? nil : targetFilterSlug
            let results = try await store.searchDump(
                dumpId: dumpId,
                query: trimmed,
                scope: scope,
                targetSlug: slug,
                limit: pageSize,
                offset: 0
            )
            guard !Task.isCancelled, generation == searchGeneration else { return }
            hits = results
            canLoadMore = results.count >= pageSize
            hasExecutedQuery = true
            isSearching = false
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == searchGeneration else { return }
            searchError = error.localizedDescription
            isSearching = false
        }
    }

    private func loadMoreHits() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isLoadingMore else { return }
        let generation = searchGeneration
        let requestDumpId = dumpId
        let requestScope = selectedScope
        let requestSlug = targetFilterSlug.isEmpty ? nil : targetFilterSlug
        let requestOffset = hits.count

        isLoadingMore = true
        paginationError = nil
        defer {
            if generation == searchGeneration {
                isLoadingMore = false
            }
        }

        do {
            let more = try await store.searchDump(
                dumpId: requestDumpId,
                query: trimmed,
                scope: requestScope,
                targetSlug: requestSlug,
                limit: pageSize,
                offset: requestOffset
            )
            guard !Task.isCancelled, generation == searchGeneration else { return }
            hits.append(contentsOf: more)
            canLoadMore = more.count >= pageSize
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == searchGeneration else { return }
            paginationError = error.localizedDescription
        }
    }
}

private struct LCDumpSearchControlsBar: View {
    @Binding var query: String
    @Binding var selectedScope: LCDumpSearchScope
    let targets: [LCDumpTargetManifest]
    @Binding var targetFilterSlug: String
    let isSearching: Bool

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                TextField("Search classes, selectors, symbols, strings…", text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)

                if isSearching {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 44, height: 44)
                } else if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, (isSearching || !query.isEmpty) ? 2 : 12)
            .frame(minHeight: 44)
            .glassEffect(.regular, in: .rect(cornerRadius: 14))
            .padding(.horizontal, 14)

            ScrollView(.horizontal, showsIndicators: false) {
                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        if targets.count > 1 {
                            Menu {
                                Button {
                                    targetFilterSlug = ""
                                } label: {
                                    Label("All Targets", systemImage: targetFilterSlug.isEmpty ? "checkmark" : "square.stack.3d.up")
                                }
                                ForEach(targets) { target in
                                    Button {
                                        targetFilterSlug = target.slug
                                    } label: {
                                        Label(target.displayName, systemImage: targetFilterSlug == target.slug ? "checkmark" : "cpu")
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "cpu")
                                        .font(.caption2)
                                    Text(selectedTargetLabel)
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.caption2)
                                }
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .fixedSize()
                        }

                        ForEach(LCDumpSearchScope.allCases) { scope in
                            let isSelected = selectedScope == scope
                            if isSelected {
                                Button {
                                    selectedScope = scope
                                } label: {
                                    Text(scope.displayName)
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.glassProminent)
                                .controlSize(.small)
                                .fixedSize()
                                .accessibilityAddTraits(.isSelected)
                            } else {
                                Button {
                                    selectedScope = scope
                                } label: {
                                    Text(scope.displayName)
                                        .font(.caption.weight(.medium))
                                }
                                .buttonStyle(.glass)
                                .controlSize(.small)
                                .fixedSize()
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 6)
            }
        }
    }

    private var selectedTargetLabel: String {
        if targetFilterSlug.isEmpty { return "All Targets" }
        return targets.first(where: { $0.slug == targetFilterSlug })?.displayName ?? targetFilterSlug
    }
}

private struct LCDumpSearchHitRow: View {
    let scopeLabel: String
    let title: String
    let subtitle: String?
    let targetSlug: String?
    let relativeFilePath: String?
    let onActivate: () -> Void
    let onCopy: () -> Void

    var body: some View {
        Button(action: onActivate) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    LCDumpBadgePill(scopeLabel, tint: scopeTint)
                    if let targetSlug {
                        Text(targetSlug)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: relativeFilePath != nil ? "chevron.right" : "doc.on.doc")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }

                Text(title)
                    .font(.subheadline.monospaced().weight(.semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)

                if let subtitle {
                    Text(subtitle)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.vertical, 2)
        }
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc", action: onCopy)
            if relativeFilePath != nil {
                Button("Open Source File", systemImage: "doc.text", action: onActivate)
            }
        }
    }

    private var scopeTint: Color {
        let lower = scopeLabel.lowercased()
        if lower.contains("objc") { return .orange }
        if lower.contains("swift") { return .pink }
        if lower.contains("symbol") { return .blue }
        if lower.contains("string") { return .teal }
        if lower.contains("entitlement") { return .purple }
        if lower.contains("dylib") { return .indigo }
        return .secondary
    }
}

// MARK: - Tab 3: Virtualized Headers Browser

private struct LCDumpHeaderRowModel: Identifiable {
    let id: String
    let name: String
    let subtitle: String?
    let kindLabel: String
    let vmAddressText: String?
    let relativePath: String
    let isSwift: Bool
}

private struct LCDumpHeadersTabView: View {
    let dumpId: String
    let targets: [LCDumpTargetManifest]
    @Binding var selectedTargetSlug: String
    let onOpenHeader: (String, String) -> Void

    private let store = LCDumpStore.shared

    @State private var allHeaderRows: [LCDumpHeaderRowModel] = []
    @State private var visibleHeaderRows: [LCDumpHeaderRowModel] = []
    @State private var kindFilter: LCDumpHeaderKindFilter = .all
    @State private var filterText = ""
    @State private var isLoading = false
    @State private var loadError: String?

    private var effectiveTargetSlug: String {
        if !selectedTargetSlug.isEmpty {
            return selectedTargetSlug
        }
        return targets.first?.slug ?? ""
    }

    var body: some View {
        VStack(spacing: 0) {
            LCDumpHeadersFilterBar(
                targets: targets,
                selectedTargetSlug: $selectedTargetSlug,
                kindFilter: $kindFilter,
                filterText: $filterText,
                totalCount: allHeaderRows.count,
                visibleCount: visibleHeaderRows.count
            )

            if effectiveTargetSlug.isEmpty {
                ContentUnavailableView(
                    "No Targets Available",
                    systemImage: "cpu",
                    description: Text("This dump does not contain any Mach-O targets.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isLoading && allHeaderRows.isEmpty {
                ProgressView("Loading header index…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loadError {
                ContentUnavailableView {
                    Label("Unable to List Headers", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(loadError)
                } actions: {
                    Button("Retry") {
                        Task { await loadHeaders() }
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.regular)
                    .buttonBorderShape(.capsule)
                    .fixedSize()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visibleHeaderRows.isEmpty {
                ContentUnavailableView(
                    allHeaderRows.isEmpty ? "No Generated Headers" : "No Matching Headers",
                    systemImage: "doc.plaintext",
                    description: Text(
                        allHeaderRows.isEmpty
                            ? "This target is encrypted or was dumped with a profile that skips header extraction."
                            : "Try clearing the filter or switching between All, ObjC, and Swift."
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(visibleHeaderRows) { row in
                        Button {
                            onOpenHeader(row.name, row.relativePath)
                        } label: {
                            LCDumpHeaderListRowView(
                                name: row.name,
                                subtitle: row.subtitle,
                                kindLabel: row.kindLabel,
                                vmAddressText: row.vmAddressText,
                                isSwift: row.isSwift
                            )
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .task(id: "\(dumpId)|\(effectiveTargetSlug)") {
            await loadHeaders()
        }
        .onChange(of: kindFilter) { _, _ in
            recomputeVisibleHeaders()
        }
        .onChange(of: filterText) { _, _ in
            recomputeVisibleHeaders()
        }
    }

    private func loadHeaders() async {
        let slug = effectiveTargetSlug
        guard !slug.isEmpty else {
            allHeaderRows = []
            visibleHeaderRows = []
            return
        }

        isLoading = true
        loadError = nil
        defer { isLoading = false }

        do {
            let items = try await store.listHeaders(dumpId: dumpId, targetSlug: slug)
            guard !Task.isCancelled else { return }
            allHeaderRows = items.map { item in
                let kindLabel = LCDumpDisplayHelpers.kindText(item.kind)
                let lowerKind = kindLabel.lowercased()
                let lowerPath = item.relativePath.lowercased()
                let isSwift = lowerKind.contains("swift") || lowerPath.hasSuffix(".swift")
                return LCDumpHeaderRowModel(
                    id: item.relativePath,
                    name: item.name,
                    subtitle: LCDumpDisplayHelpers.nonEmpty(item.subtitle),
                    kindLabel: kindLabel,
                    vmAddressText: LCDumpDisplayHelpers.formatAddress(item.vmAddress),
                    relativePath: item.relativePath,
                    isSwift: isSwift
                )
            }
            recomputeVisibleHeaders()
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
    }

    private func recomputeVisibleHeaders() {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        visibleHeaderRows = allHeaderRows.filter { row in
            switch kindFilter {
            case .all:
                break
            case .objc:
                if row.isSwift { return false }
            case .swift:
                if !row.isSwift { return false }
            }
            guard !q.isEmpty else { return true }
            return row.name.localizedCaseInsensitiveContains(q)
                || (row.subtitle?.localizedCaseInsensitiveContains(q) ?? false)
                || row.kindLabel.localizedCaseInsensitiveContains(q)
        }
    }
}

private struct LCDumpHeadersFilterBar: View {
    let targets: [LCDumpTargetManifest]
    @Binding var selectedTargetSlug: String
    @Binding var kindFilter: LCDumpHeaderKindFilter
    @Binding var filterText: String
    let totalCount: Int
    let visibleCount: Int

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if targets.count > 1 {
                    LCDumpTargetSelectorMenu(targets: targets, selectedTargetSlug: $selectedTargetSlug)
                }

                Picker("Header Kind", selection: $kindFilter) {
                    ForEach(LCDumpHeaderKindFilter.allCases) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
            }
            .padding(.horizontal, 14)

            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                TextField("Filter \(totalCount) headers…", text: $filterText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                if !filterText.isEmpty {
                    Button {
                        filterText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear header filter")
                }

                if totalCount > 0 {
                    Text("\(visibleCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 4)
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, !filterText.isEmpty ? 4 : 12)
            .frame(minHeight: 44)
            .glassEffect(.regular, in: .rect(cornerRadius: 12))
            .padding(.horizontal, 14)
            .padding(.bottom, 6)
        }
    }
}

private struct LCDumpHeaderListRowView: View {
    let name: String
    let subtitle: String?
    let kindLabel: String
    let vmAddressText: String?
    let isSwift: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(name)
                    .font(.subheadline.monospaced().weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                LCDumpBadgePill(kindLabel, tint: isSwift ? .pink : .orange)
            }

            if subtitle != nil || vmAddressText != nil {
                HStack(spacing: 8) {
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if let vmAddressText {
                        Text(vmAddressText)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Tab 4: Metadata & Categorized Strings

private struct LCDumpMetadataTabView: View {
    let dumpId: String
    let dumpDirectoryURL: URL
    let targets: [LCDumpTargetManifest]
    @Binding var selectedTargetSlug: String
    let onOpenFile: (String, String) -> Void

    @State private var groups: [LCDumpMetadataSectionGroup] = []
    @State private var isScanning = false

    private var effectiveTargetSlug: String {
        if !selectedTargetSlug.isEmpty {
            return selectedTargetSlug
        }
        return targets.first?.slug ?? ""
    }

    var body: some View {
        VStack(spacing: 0) {
            if targets.count > 1 {
                HStack {
                    LCDumpTargetSelectorMenu(targets: targets, selectedTargetSlug: $selectedTargetSlug)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 6)
            }

            if isScanning && groups.isEmpty {
                ProgressView("Checking metadata files…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(groups) { group in
                        Section(group.title) {
                            ForEach(group.entries) { entry in
                                Button {
                                    onOpenFile(entry.title, entry.relativePath)
                                } label: {
                                    LCDumpMetadataRowView(
                                        title: entry.title,
                                        subtitle: entry.subtitle,
                                        relativePath: entry.relativePath,
                                        systemImage: entry.systemImage,
                                        exists: entry.exists,
                                        sizeBytes: entry.sizeBytes
                                    )
                                }
                                .disabled(!entry.exists)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .task(id: "\(dumpId)|\(effectiveTargetSlug)") {
            await scanMetadataFiles()
        }
    }

    private func scanMetadataFiles() async {
        let baseURL = dumpDirectoryURL
        let slug = effectiveTargetSlug
        isScanning = true
        defer { isScanning = false }

        let scanned = (try? await lcRunOffMain { () -> [LCDumpMetadataSectionGroup] in
            let fm = FileManager.default
            func entry(title: String, subtitle: String, path: String, icon: String) -> LCDumpMetadataFileEntry {
                let fullURL = baseURL.appendingPathComponent(path)
                let exists = fm.fileExists(atPath: fullURL.path)
                let size: Int64? = exists
                    ? ((try? fm.attributesOfItem(atPath: fullURL.path)[.size] as? NSNumber)?.int64Value)
                    : nil
                return LCDumpMetadataFileEntry(
                    title: title,
                    subtitle: subtitle,
                    relativePath: path,
                    systemImage: icon,
                    exists: exists,
                    sizeBytes: size
                )
            }

            var result: [LCDumpMetadataSectionGroup] = [
                LCDumpMetadataSectionGroup(
                    id: "bundle",
                    title: "Bundle & Dump Manifest",
                    entries: [
                        entry(title: "Bundle Info.plist", subtitle: "Parsed Info.plist metadata", path: "bundle/info.json", icon: "info.circle.fill"),
                        entry(title: "Provisioning Profile", subtitle: "Embedded mobileprovision summary", path: "bundle/mobileprovision.json", icon: "signature"),
                        entry(title: "Dump Summary", subtitle: "Human-readable overview report", path: "SUMMARY.md", icon: "doc.richtext"),
                        entry(title: "Dump Manifest", subtitle: "Machine-readable schema & counts", path: "manifest.json", icon: "curlybraces")
                    ]
                )
            ]

            if !slug.isEmpty {
                result.append(LCDumpMetadataSectionGroup(
                    id: "macho",
                    title: "Mach-O Structure (\(slug))",
                    entries: [
                        entry(title: "Entitlements (XML)", subtitle: "Code-signed XML entitlements plist", path: "targets/\(slug)/macho/entitlements.plist", icon: "key.fill"),
                        entry(title: "Entitlements (DER)", subtitle: "Decoded ASN.1 DER entitlements", path: "targets/\(slug)/macho/der_entitlements.xml", icon: "key.viewfinder"),
                        entry(title: "Linked Libraries", subtitle: "LC_LOAD_DYLIB & @rpath dependencies", path: "targets/\(slug)/macho/dylibs.json", icon: "link"),
                        entry(title: "Code Signature", subtitle: "SuperBlob, CodeDirectory, flags & CDHash", path: "targets/\(slug)/macho/codesign.json", icon: "checkmark.seal.fill"),
                        entry(title: "Compatibility Doctor", subtitle: "LiveContainer compatibility findings", path: "targets/\(slug)/macho/compatibility.json", icon: "stethoscope"),
                        entry(title: "Segments & Sections", subtitle: "VM layout, protections & section map", path: "targets/\(slug)/macho/segments.json", icon: "square.stack.3d.down.right.fill"),
                        entry(title: "Load Commands", subtitle: "Parsed Mach-O load command table", path: "targets/\(slug)/macho/load_commands.json", icon: "list.number"),
                        entry(title: "Function Starts", subtitle: "LC_FUNCTION_STARTS address & size table", path: "targets/\(slug)/macho/function_starts.jsonl", icon: "function")
                    ]
                ))

                result.append(LCDumpMetadataSectionGroup(
                    id: "strings",
                    title: "Categorized Strings (\(slug))",
                    entries: [
                        entry(title: "URLs & Endpoints", subtitle: "HTTP/HTTPS/WS endpoints extracted from binary", path: "targets/\(slug)/strings/urls.txt", icon: "globe"),
                        entry(title: "URL Schemes", subtitle: "Deep links & custom scheme handlers", path: "targets/\(slug)/strings/schemes.txt", icon: "arrow.triangle.branch"),
                        entry(title: "Filesystem Paths", subtitle: "Embedded paths, bundles & private frameworks", path: "targets/\(slug)/strings/paths.txt", icon: "folder.badge.questionmark"),
                        entry(title: "Identifiers", subtitle: "Reverse-DNS identifiers, domains & keys", path: "targets/\(slug)/strings/identifiers.txt", icon: "tag.fill")
                    ]
                ))
            }

            return result
        }) ?? []

        if !Task.isCancelled {
            groups = scanned
        }
    }
}

private struct LCDumpMetadataRowView: View {
    let title: String
    let subtitle: String
    let relativePath: String
    let systemImage: String
    let exists: Bool
    let sizeBytes: Int64?

    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.body)
                .foregroundStyle(exists ? Color.accentColor : Color.secondary)
                .frame(width: iconWidth)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(exists ? .primary : .secondary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Text(relativePath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            if exists, let sizeBytes {
                Text(LCDumpDisplayHelpers.formatBytes(sizeBytes))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else if !exists {
                Text("Not Present")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Tab 5: Persistent Notes Notebook

private struct LCDumpNotesTabView: View {
    let dumpId: String
    @Binding var pendingNoteDraft: LCDumpPendingNoteDraft?
    let onSaved: (String) -> Void

    private let store = LCDumpStore.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedFile: LCDumpNoteFile = .findings
    @State private var savedText = ""
    @State private var draftText = ""
    @State private var isLoading = false
    @State private var isSaving = false
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var pendingSwitchFile: LCDumpNoteFile?

    private var hasUnsavedChanges: Bool {
        !isLoading && loadError == nil && draftText != savedText
    }

    var body: some View {
        VStack(spacing: 0) {
            LCDumpNotesToolbarHeader(
                selectedFile: selectedFile,
                hasUnsavedChanges: hasUnsavedChanges,
                isSaving: isSaving,
                onSelectFile: { nextFile in
                    guard nextFile != selectedFile else { return }
                    if hasUnsavedChanges {
                        pendingSwitchFile = nextFile
                    } else {
                        selectedFile = nextFile
                    }
                },
                onRevert: {
                    draftText = savedText
                    pendingNoteDraft = nil
                },
                onSave: {
                    Task { await saveCurrentNote(showToast: true) }
                }
            )

            if let loadError {
                ContentUnavailableView {
                    Label("Unable to Read Note", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(loadError)
                } actions: {
                    Button("Retry") {
                        Task { await loadSelectedNote() }
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.regular)
                    .buttonBorderShape(.capsule)
                    .fixedSize()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isLoading {
                ProgressView("Loading \(selectedFile.rawValue)…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        GlassEffectContainer(spacing: 6) {
                            HStack(spacing: 6) {
                                LCDumpNoteSnippetChip(title: "# Heading") {
                                    appendSnippet("\n## ")
                                }
                                LCDumpNoteSnippetChip(title: "- Bullet") {
                                    appendSnippet("\n- ")
                                }
                                LCDumpNoteSnippetChip(title: "`Symbol`") {
                                    appendSnippet(" `symbol`")
                                }
                                LCDumpNoteSnippetChip(title: "Timestamp") {
                                    appendSnippet("\n### \(Date().formatted(date: .abbreviated, time: .shortened))\n")
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                    }

                    TextEditor(text: $draftText)
                        .font(.body.monospaced())
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color(.secondarySystemGroupedBackground))
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 12)
                        .accessibilityLabel("Markdown note editor for \(selectedFile.rawValue)")
                }
            }
        }
        .confirmationDialog("Unsaved Changes", item: $pendingSwitchFile, titleVisibility: .visible) { nextFile in
            Button("Save & Switch") {
                Task {
                    if await saveCurrentNote(showToast: true) {
                        selectedFile = nextFile
                    }
                }
            }
            Button("Discard Changes", role: .destructive) {
                draftText = savedText
                pendingNoteDraft = nil
                selectedFile = nextFile
            }
            Button("Cancel", role: .cancel) {}
        } message: { nextFile in
            Text("Save your edits to \(selectedFile.rawValue) before opening \(nextFile.rawValue)?")
        }
        .alert("Save Failed", item: $saveError) { _ in
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .task(id: "\(dumpId)|\(selectedFile.rawValue)") {
            await loadSelectedNote()
        }
        .onChange(of: draftText) { _, _ in
            syncPendingNoteDraft()
        }
        .task(id: "\(dumpId)|\(selectedFile.rawValue)|\(draftText)") {
            guard hasUnsavedChanges else { return }
            do {
                try await Task.sleep(for: .milliseconds(800))
            } catch {
                return
            }
            while isSaving && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled, hasUnsavedChanges else { return }
            await saveCurrentNote(showToast: false)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase != .active {
                flushPendingSaveInBackground()
            }
        }
        .onDisappear {
            flushPendingSaveInBackground()
        }
    }

    private func syncPendingNoteDraft() {
        if hasUnsavedChanges {
            pendingNoteDraft = LCDumpPendingNoteDraft(
                dumpId: dumpId,
                fileName: selectedFile.rawValue,
                content: draftText
            )
        } else if pendingNoteDraft?.dumpId == dumpId && pendingNoteDraft?.fileName == selectedFile.rawValue {
            pendingNoteDraft = nil
        }
    }

    private func flushPendingSaveInBackground() {
        guard hasUnsavedChanges, !isSaving else { return }
        let targetDumpId = dumpId
        let fileName = selectedFile.rawValue
        let contentToSave = draftText
        let storeRef = store
        Task {
            do {
                try await storeRef.saveNote(
                    dumpId: targetDumpId,
                    fileName: fileName,
                    content: contentToSave,
                    append: false
                )
                if dumpId == targetDumpId && selectedFile.rawValue == fileName && draftText == contentToSave {
                    savedText = contentToSave
                    if pendingNoteDraft?.dumpId == targetDumpId && pendingNoteDraft?.fileName == fileName {
                        pendingNoteDraft = nil
                    }
                }
            } catch {
                // Best-effort flush during backgrounding/navigation; draft stays intact if still mounted
            }
        }
    }

    private func loadSelectedNote() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            let content = try await store.readNote(dumpId: dumpId, fileName: selectedFile.rawValue)
            guard !Task.isCancelled else { return }
            savedText = content
            draftText = content
            if pendingNoteDraft?.dumpId == dumpId && pendingNoteDraft?.fileName == selectedFile.rawValue {
                pendingNoteDraft = nil
            }
        } catch {
            guard !Task.isCancelled else { return }
            if case LCDumpStoreError.fileNotFound = error {
                savedText = ""
                draftText = ""
            } else {
                loadError = error.localizedDescription
            }
        }
    }

    @discardableResult
    private func saveCurrentNote(showToast: Bool) async -> Bool {
        let contentToSave = draftText
        let fileName = selectedFile.rawValue
        isSaving = true
        defer { isSaving = false }
        do {
            try await store.saveNote(
                dumpId: dumpId,
                fileName: fileName,
                content: contentToSave,
                append: false
            )
            savedText = contentToSave
            syncPendingNoteDraft()
            if showToast {
                onSaved(fileName)
            }
            return true
        } catch {
            saveError = error.localizedDescription
            return false
        }
    }

    private func appendSnippet(_ snippet: String) {
        if draftText.isEmpty && snippet.hasPrefix("\n") {
            draftText.append(String(snippet.dropFirst()))
        } else {
            draftText.append(snippet)
        }
    }
}

private struct LCDumpNotesToolbarHeader: View {
    let selectedFile: LCDumpNoteFile
    let hasUnsavedChanges: Bool
    let isSaving: Bool
    let onSelectFile: (LCDumpNoteFile) -> Void
    let onRevert: () -> Void
    let onSave: () -> Void

    private var fileSelectionBinding: Binding<LCDumpNoteFile> {
        Binding(
            get: { selectedFile },
            set: { onSelectFile($0) }
        )
    }

    @ViewBuilder
    private var actionButtons: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                if hasUnsavedChanges {
                    Button("Revert", action: onRevert)
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .fixedSize()
                }

                Button(action: onSave) {
                    if isSaving {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Save", systemImage: "square.and.arrow.down")
                            .font(.subheadline.weight(.semibold))
                    }
                }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
                .buttonBorderShape(.capsule)
                .fixedSize()
                .layoutPriority(1)
                .disabled(!hasUnsavedChanges || isSaving)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Picker("Note File", selection: fileSelectionBinding) {
                        ForEach(LCDumpNoteFile.allCases) { file in
                            Text(file.displayName).tag(file)
                        }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize(horizontal: true, vertical: false)

                    Spacer(minLength: 8)

                    actionButtons
                }

                VStack(alignment: .leading, spacing: 8) {
                    Picker("Note File", selection: fileSelectionBinding) {
                        ForEach(LCDumpNoteFile.allCases) { file in
                            Text(file.displayName).tag(file)
                        }
                    }
                    .pickerStyle(.segmented)

                    HStack {
                        Spacer(minLength: 8)
                        actionButtons
                    }
                }
            }

            HStack(spacing: 8) {
                LCDumpBadgePill(
                    isSaving ? "Saving…" : (hasUnsavedChanges ? "Unsaved edits" : "Saved"),
                    systemImage: isSaving ? "arrow.trianglehead.2.clockwise" : (hasUnsavedChanges ? "circle.fill" : "checkmark.circle.fill"),
                    tint: isSaving ? .blue : (hasUnsavedChanges ? .orange : .green)
                )
                Text("Auto-saves & preserved across re-dumps")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 6)
    }
}

private struct LCDumpNoteSnippetChip: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .font(.caption.monospaced())
            .buttonStyle(.glass)
            .controlSize(.small)
            .fixedSize()
    }
}

// MARK: - Shared Target Selector Menu

private struct LCDumpTargetSelectorMenu: View {
    let targets: [LCDumpTargetManifest]
    @Binding var selectedTargetSlug: String

    private var activeTargetName: String {
        targets.first(where: { $0.slug == selectedTargetSlug })?.displayName
            ?? targets.first?.displayName
            ?? "Target"
    }

    var body: some View {
        Menu {
            ForEach(targets) { target in
                Button {
                    selectedTargetSlug = target.slug
                } label: {
                    Label(
                        "\(target.displayName) (\(LCDumpDisplayHelpers.kindText(target.kind)))",
                        systemImage: target.slug == selectedTargetSlug ? "checkmark" : "cpu"
                    )
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "cpu.fill")
                    .font(.caption)
                Text(activeTargetName)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
            }
        }
        .buttonStyle(.glass)
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel("Select Mach-O target: \(activeTargetName)")
    }
}

// MARK: - Monospaced File & Header Reader Sheet

/// Monospaced selectable code/text sheet for reading dumped `.h`, `.swift`,
/// `.json`, `.txt`, and `.md` files with pagination, Copy, Share, and Ask Agent actions.
struct LCDumpFileReaderSheet: View {
    let dumpId: String
    let title: String
    let relativePath: String
    let onAskAgent: ((String) -> Void)?

    private let store = LCDumpStore.shared
    private let pageLineCount = 400
    @Environment(\.dismiss) private var dismiss

    @State private var content = ""
    @State private var nextStartLine = 1
    @State private var canLoadMore = false
    @State private var isLoading = true
    @State private var isLoadingMore = false
    @State private var wrapLines = false
    @State private var copied = false
    @State private var loadError: String?
    @State private var shareItem: LCDumpShareItem?
    @State private var shareError: String?

    init(
        dumpId: String,
        title: String,
        relativePath: String,
        onAskAgent: ((String) -> Void)? = nil
    ) {
        self.dumpId = dumpId
        self.title = title
        self.relativePath = relativePath
        self.onAskAgent = onAskAgent
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(relativePath)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button {
                        wrapLines.toggle()
                    } label: {
                        Label(wrapLines ? "Wrapped" : "No Wrap", systemImage: wrapLines ? "text.justify.left" : "arrow.left.and.right.text.vertical")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)

                if isLoading && content.isEmpty {
                    ProgressView("Reading file…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let loadError, content.isEmpty {
                    ContentUnavailableView(
                        "Unable to Read File",
                        systemImage: "doc.text.magnifyingglass",
                        description: Text(loadError)
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(wrapLines ? [.vertical] : [.vertical, .horizontal]) {
                        VStack(alignment: .leading, spacing: 14) {
                            Text(content.isEmpty ? "(Empty file)" : content)
                                .font(.caption.monospaced())
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: !wrapLines, vertical: false)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            if canLoadMore {
                                Button {
                                    Task { await loadNextPage() }
                                } label: {
                                    if isLoadingMore {
                                        ProgressView()
                                    } else {
                                        Label("Load Next \(pageLineCount) Lines", systemImage: "arrow.down.circle")
                                            .font(.subheadline.weight(.semibold))
                                    }
                                }
                                .buttonStyle(.bordered)
                                .fixedSize()
                                .disabled(isLoadingMore)
                            }
                        }
                        .padding()
                    }
                    .environment(\.layoutDirection, .leftToRight)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if let onAskAgent {
                        Button {
                            let prompt = "Inspect `\(relativePath)` inside binary dump `\(dumpId)` and explain its key symbols, methods, or findings."
                            dismiss()
                            onAskAgent(prompt)
                        } label: {
                            Image(systemName: "sparkles")
                        }
                        .accessibilityLabel("Ask Agent About File")
                    }

                    Button {
                        UIPasteboard.general.string = content
                        copied = true
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    }
                    .disabled(content.isEmpty)
                    .accessibilityLabel(copied ? "Copied" : "Copy File Contents")

                    Button {
                        Task { await shareFile() }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .disabled(isLoading && content.isEmpty)
                    .accessibilityLabel("Share File")
                }
            }
            .sheet(item: $shareItem) { item in
                ActivityViewController(activityItems: [item.url])
                    .presentationDetents([.medium, .large])
            }
            .alert("Share Failed", item: $shareError) { _ in
                Button("lc.common.ok".loc, role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .task(id: "\(dumpId)|\(relativePath)") {
                let lower = relativePath.lowercased()
                wrapLines = lower.hasSuffix(".md") || lower.hasSuffix(".json") || lower.hasSuffix(".txt")
                await loadInitialContent()
            }
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(1.4))
                guard !Task.isCancelled else { return }
                copied = false
            }
        }
    }

    private func loadInitialContent() async {
        isLoading = true
        loadError = nil
        content = ""
        nextStartLine = 1
        canLoadMore = false
        defer { isLoading = false }

        do {
            let page = try await store.readRelativeTextPage(
                dumpId: dumpId,
                relativePath: relativePath,
                maxLines: pageLineCount,
                startLine: 1
            )
            guard !Task.isCancelled else { return }
            content = page.text
            nextStartLine = page.nextStartLine
            canLoadMore = page.hasMore
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
    }

    private func loadNextPage() async {
        guard !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await store.readRelativeTextPage(
                dumpId: dumpId,
                relativePath: relativePath,
                maxLines: pageLineCount,
                startLine: nextStartLine
            )
            guard !Task.isCancelled else { return }
            if page.lineCount == 0 {
                canLoadMore = false
            } else {
                if !content.isEmpty && !content.hasSuffix("\n") {
                    content.append("\n")
                }
                content.append(page.text)
                nextStartLine = page.nextStartLine
                canLoadMore = page.hasMore
            }
        } catch {
            shareError = error.localizedDescription
        }
    }

    private func shareFile() async {
        let suggestedName = (relativePath as NSString).lastPathComponent.isEmpty
            ? "\(title).txt"
            : (relativePath as NSString).lastPathComponent
        do {
            let url = try await store.copyRelativeFileForSharing(
                dumpId: dumpId,
                relativePath: relativePath,
                suggestedName: suggestedName
            )
            shareItem = LCDumpShareItem(url: url)
        } catch {
            shareError = error.localizedDescription
        }
    }
}
