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

struct LCDumpPendingNoteDraft: Equatable {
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

// MARK: - Shared Target Selector Menu

struct LCDumpTargetSelectorMenu: View {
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
