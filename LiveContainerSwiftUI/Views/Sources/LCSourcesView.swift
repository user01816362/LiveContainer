//
//  LCSourcesView.swift
//  LiveContainerSwiftUI
//
//  Sources tab view and expandable source section list.
//

import SwiftUI
import UIKit

struct LCSourcesView: View {
    @ObservedObject private var viewModel = AltStoreSourcesViewModel.shared
    @State private var errorMessage: String?
    @State private var sourcePendingRemoval: AltStoreSourcesViewModel.SourceItem?
    @StateObject private var searchContext: SearchContext = SearchContext()
    @State private var expandedSources: Set<URL> = []
    @State private var isManagingSources = false
    @State private var versionHistoryTarget: LCVersionHistoryTarget?

    @EnvironmentObject private var sharedModel: SharedModel
    @EnvironmentObject private var downloadManager: LCDownloadManager

    @State private var isViewAppeared = false
    @State private var sourceToEdit: AltStoreSourcesViewModel.SourceItem?
    @State private var editedSourceURL = ""
    @State private var sourceToast: String?

    var body: some View {
        sourcesNavigationStack
            .alert("lc.common.error".loc, item: $errorMessage) { _ in
                Button("lc.common.ok".loc, role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .confirmationDialog(
                "lc.sources.removeConfirmation.title".loc,
                item: $sourcePendingRemoval,
                titleVisibility: .visible
            ) { source in
                Button("lc.common.remove".loc, role: .destructive) {
                    viewModel.removeSource(source)
                }
                Button("lc.common.cancel".loc, role: .cancel) {}
            } message: { source in
                Text("lc.sources.removeConfirmation.message %@".localizeWithFormat(source.displayName))
            }
            .sheet(isPresented: $isManagingSources) {
                ManageSourcesSheet(
                    viewModel: viewModel,
                    isPresented: $isManagingSources,
                    onAdd: { rawValue in
                        await handleAddSource(rawValue)
                    }
                )
                .presentationDetents([.large])
            }
            .sheet(item: $versionHistoryTarget) { target in
                LCAppVersionsView(target: target, isPresentedAsSheet: true)
                    .presentationDetents([.large])
            }
            .alert("lc.sources.editSource".loc, isPresented: Binding<Bool>(
                get: { sourceToEdit != nil },
                set: { if !$0 { sourceToEdit = nil } }
            )) {
                TextField("https://example.com/source.json", text: $editedSourceURL)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                Button("lc.common.done".loc) {
                    guard let target = sourceToEdit else { return }
                    let newValue = editedSourceURL
                    sourceToEdit = nil
                    Task {
                        if let error = await viewModel.replaceSource(target, with: newValue) {
                            errorMessage = error
                        } else {
                            sourceToast = "lc.sources.sourceUpdated".loc
                        }
                    }
                }
                Button("lc.common.cancel".loc, role: .cancel) {
                    sourceToEdit = nil
                }
            }
            .lcToast(message: $sourceToast)
    }

    private var sourcesNavigationStack: some View {
        NavigationStack {
            Group {
                if viewModel.sources.isEmpty {
                    emptySourcesPlaceholder
                } else {
                    sourcesScrollContent
                }
            }
            .navigationTitle("lc.tabView.sources".loc)
            .toolbar {
                sourcesToolbar
            }
        }
        .searchable(text: $searchContext.query, placement: .navigationBarDrawer(displayMode: .always))
        .onAppear {
            if sharedModel.selectedTab == .sources {
                viewModel.loadSourcesIfNeeded()
            }
            if !isViewAppeared {
                guard sharedModel.selectedTab == .sources, let link = sharedModel.deepLink else { return }
                sharedModel.deepLink = nil
                handleURL(url: link)
                isViewAppeared = true
            }
        }
        .onChange(of: sharedModel.selectedTab) { _, tab in
            if tab == .sources {
                viewModel.loadSourcesIfNeeded()
            }
        }
        .onChange(of: viewModel.sources) { _, newSources in
            let newSet = Set(newSources.map { $0.id })
            expandedSources = expandedSources.intersection(newSet)
        }
        .onChange(of: sharedModel.deepLink) { _, link in
            guard sharedModel.selectedTab == .sources, let link else { return }
            sharedModel.deepLink = nil
            handleURL(url: link)
        }
    }

    private var emptySourcesPlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "link.badge.plus")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("lc.sources.empty".loc)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var sourcesScrollContent: some View {
        let filteredRows = viewModel.sources.map { item in
            (item: item, apps: filteredApps(for: item))
        }
        let totalCount = filteredRows.reduce(0) { $0 + $1.apps.count }

        let allInstalledApps = sharedModel.isHiddenAppUnlocked
            ? (sharedModel.apps + sharedModel.hiddenApps)
            : sharedModel.apps
        let installedAppsByBundleId = Dictionary(
            allInstalledApps.compactMap { app -> (String, LCAppModel)? in
                guard let bid = app.appInfo.bundleIdentifier(), !bid.isEmpty else { return nil }
                return (bid.lowercased(), app)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let updateCandidatesByKey = Dictionary(
            viewModel.availableUpdates.map {
                (AltStoreSourcesViewModel.sourceBundleLookupKey(sourceURL: $0.sourceURL, bundleId: $0.sourceApp.bundleIdentifier), $0)
            },
            uniquingKeysWith: { first, _ in first }
        )

        return ScrollView {
            LazyVStack(spacing: 16) {
                if !viewModel.availableUpdates.isEmpty {
                    updatesSummaryBanner
                        .padding(.horizontal)
                }

                ForEach(filteredRows, id: \.item.id) { row in
                    sourceRowView(
                        for: row.item,
                        filteredApps: row.apps,
                        installedAppsByBundleId: installedAppsByBundleId,
                        updateCandidatesByKey: updateCandidatesByKey
                    )
                }

                if totalCount == 0 {
                    VStack(spacing: 8) {
                        Text("lc.sources.section.noApps".loc)
                            .foregroundStyle(.gray)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 160, alignment: .center)
                    .padding(.horizontal)
                }
            }
            .padding(.vertical)
        }
        .refreshable {
            await viewModel.refreshAllSources(force: true)
        }
    }

    private func sourceRowView(
        for item: AltStoreSourcesViewModel.SourceItem,
        filteredApps apps: [AltStoreSourceApp],
        installedAppsByBundleId: [String: LCAppModel],
        updateCandidatesByKey: [String: LCAppUpdateCandidate]
    ) -> some View {
        AltStoreSourceSectionView(
            item: item,
            filteredApps: apps,
            isFiltering: isFiltering,
            isExpanded: expandedSources.contains(item.id),
            installedAppsByBundleId: installedAppsByBundleId,
            updateCandidatesByKey: updateCandidatesByKey,
            onRefresh: { Task { await viewModel.refreshSource(item) } },
            onInstall: { sourceApp in
                install(app: sourceApp, from: item)
            },
            onShowVersions: { sourceApp in
                let installed = installedAppsByBundleId[sourceApp.bundleIdentifier.lowercased()]
                    ?? viewModel.installedApp(matching: sourceApp)
                versionHistoryTarget = LCVersionHistoryTarget(
                    sourceApp: sourceApp,
                    sourceURL: item.url,
                    installedApp: installed
                )
            },
            onRemove: { sourcePendingRemoval = item },
            onCopy: {
                UIPasteboard.general.string = item.url.absoluteString
                sourceToast = "lc.sources.sourceCopied".loc
            },
            onEdit: {
                editedSourceURL = item.url.absoluteString
                sourceToEdit = item
            },
            toggleExpanded: { toggleExpansion(for: item.id) }
        )
        .padding(.horizontal)
        .animation(.easeInOut, value: apps.count)
    }

    @ToolbarContentBuilder
    private var sourcesToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if viewModel.isRefreshingAll {
                ProgressView()
            } else {
                Button("lc.sources.refreshAll".loc, systemImage: "arrow.clockwise") {
                    Task { await viewModel.refreshAllSources(force: true) }
                }
            }
        }
        ToolbarItem(placement: .topBarPinnedTrailing) {
            Button("lc.sources.addSource".loc, systemImage: "plus") {
                isManagingSources = true
            }
        }
    }

    private var updatesSummaryBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("\(viewModel.availableUpdates.count) Updates Available", systemImage: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.headline)
                Spacer()
                Button {
                    viewModel.enqueueUpdateAll()
                } label: {
                    Text("Update All")
                        .lineLimit(1)
                        .fixedSize()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(viewModel.availableUpdates) { candidate in
                        HStack(spacing: 8) {
                            Text(candidate.installedApp.displayName)
                                .font(.caption.bold())
                            Text("→ \(candidate.latestVersion.version)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button {
                                viewModel.enqueueUpdate(candidate)
                            } label: {
                                Image(systemName: "arrow.down.circle.fill")
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.secondary.opacity(0.15), in: .capsule)
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
        .padding()
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color(uiColor: .separator).opacity(0.35), lineWidth: 0.5)
        }
    }

    private var isFiltering: Bool {
        !searchContext.debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func filteredApps(for item: AltStoreSourcesViewModel.SourceItem) -> [AltStoreSourceApp] {
        guard let source = item.source else { return [] }
        let query = searchContext.debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return source.apps
        }
        let lower = query.lowercased()
        return source.apps.filter { app in
            app.name.lowercased().contains(lower) ||
            app.bundleIdentifier.lowercased().contains(lower) ||
            (app.developerName?.lowercased().contains(lower) ?? false) ||
            (app.subtitle?.lowercased().contains(lower) ?? false)
        }
    }

    @MainActor
    private func handleAddSource(_ rawValue: String) async -> Bool {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let error = await viewModel.addSource(from: trimmed)
        if let error {
            errorMessage = error
            return false
        }
        return true
    }

    @MainActor
    private func install(app: AltStoreSourceApp, from sourceItem: AltStoreSourcesViewModel.SourceItem) {
        guard let latest = app.latestVersion else {
            errorMessage = "lc.sources.error.missingDownload".loc
            return
        }
        let existing = viewModel.installedApp(matching: app)
        downloadManager.enqueueAppDownload(
            url: latest.downloadURL,
            displayName: "\(app.name) \(latest.version)",
            iconURL: app.iconURL,
            sourceURL: sourceItem.url.absoluteString,
            version: latest.version,
            buildVersion: latest.buildVersion,
            targetAppBundleId: app.bundleIdentifier,
            targetRelativePath: existing?.appInfo.relativeBundlePath,
            expectedBytes: latest.size
        )
    }

    private func toggleExpansion(for id: URL) {
        withAnimation(.easeInOut) {
            if expandedSources.contains(id) {
                expandedSources.remove(id)
            } else {
                expandedSources.insert(id)
            }
        }
    }

    func handleURL(url: URL) {
        if url.host == "source",
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let sourceUrl = components.queryItems?.first(where: { $0.name == "url" })?.value {
            DataManager.shared.model.selectedTab = .sources
            Task { await handleAddSource(sourceUrl) }
        }
    }
}

private struct AltStoreSourceSectionView: View {
    let item: AltStoreSourcesViewModel.SourceItem
    let filteredApps: [AltStoreSourceApp]
    let isFiltering: Bool
    let isExpanded: Bool
    let installedAppsByBundleId: [String: LCAppModel]
    let updateCandidatesByKey: [String: LCAppUpdateCandidate]
    let onRefresh: () -> Void
    let onInstall: (AltStoreSourceApp) -> Void
    let onShowVersions: (AltStoreSourceApp) -> Void
    let onRemove: () -> Void
    let onCopy: () -> Void
    let onEdit: () -> Void
    let toggleExpanded: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                Button(action: toggleExpanded) {
                    HStack(spacing: 10) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .foregroundStyle(.secondary)
                        SourceIconView(url: item.primaryIconURL, pointSize: 36)
                            .frame(width: 36, height: 36)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        Text(item.source?.name ?? item.displayName)
                            .font(.system(.title2).bold())
                    }
                }
                .buttonStyle(.plain)
                Spacer()
                if item.isLoading {
                    ProgressView()
                } else {
                    Menu {
                        Button("lc.sources.copySource".loc, systemImage: "doc.on.doc", action: onCopy)
                        Button("lc.sources.editSource".loc, systemImage: "pencil", action: onEdit)
                        Button("lc.sources.refresh".loc, systemImage: "arrow.clockwise", action: onRefresh)
                        Button("lc.sources.removeSource".loc, systemImage: "trash", role: .destructive, action: onRemove)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .imageScale(.large)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let subtitle = item.source?.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if item.source == nil, let host = item.url.host {
                Text(host)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if let error = item.error {
                VStack(alignment: .leading, spacing: 6) {
                    Text("lc.sources.section.error".loc)
                        .font(.subheadline)
                        .bold()
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("lc.sources.refresh".loc, action: onRefresh)
                        .font(.footnote)
                }
                .padding()
                .background(Color(uiColor: UIColor.secondarySystemBackground), in: .rect(cornerRadius: 18))
            } else if let source = item.source, isExpanded || isFiltering {
                LazyVStack(spacing: 12) {
                    ForEach(filteredApps[0..<min(50, filteredApps.count)]) { app in
                        let bundleKey = app.bundleIdentifier.lowercased()
                        let updateKey = AltStoreSourcesViewModel.sourceBundleLookupKey(sourceURL: item.url, bundleId: app.bundleIdentifier)
                        LCSourceAppBanner(
                            app: app,
                            source: source,
                            sourceURL: item.url,
                            installedApp: installedAppsByBundleId[bundleKey],
                            updateCandidate: updateCandidatesByKey[updateKey],
                            installAction: onInstall,
                            versionsAction: onShowVersions
                        )
                    }
                    if filteredApps.isEmpty {
                        if source.apps.isEmpty || isFiltering {
                            Text("lc.sources.section.noApps".loc)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else if filteredApps.count > 50 {
                        Text("lc.sources.section.tooManyApps".loc)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else if item.isLoading {
                ProgressView("lc.sources.loading".loc)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
