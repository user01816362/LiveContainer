//
//  LCDumpSearchTabView.swift
//  LiveContainerSwiftUI
//
//  Debounced SQLite3 FTS5 full-text search tab for LCDumpDetailView.
//

import SwiftUI
import UIKit

// MARK: - Tab 2: FTS5 Search

struct LCDumpSearchTabView: View {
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
