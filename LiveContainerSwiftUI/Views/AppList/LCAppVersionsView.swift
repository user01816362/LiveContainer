//
//  LCAppVersionsView.swift
//  LiveContainerSwiftUI
//
//  Multi-source version history, release notes, mirror selection,
//  and safe downgrade UI built for Swift 6 / iOS 27.
//

import SwiftUI
import UIKit

struct LCVersionHistoryTarget: Identifiable, Hashable, Sendable {
    let id: String
    let bundleIdentifier: String
    let fallbackDisplayName: String
    let fallbackIconURL: URL?
    let targetRelativeBundlePath: String?
    let preferredSourceURL: URL?
    let screenshotURLs: [URL]
    let aboutText: String?

    @MainActor
    init(app: LCAppModel) {
        let relPath = app.appInfo.relativeBundlePath
        let bundleId = app.appInfo.bundleIdentifier() ?? app.bundleIdentifier
        self.id = relPath ?? bundleId
        self.bundleIdentifier = bundleId
        self.fallbackDisplayName = app.displayName
        self.fallbackIconURL = nil
        self.targetRelativeBundlePath = relPath
        self.preferredSourceURL = app.appInfo.sourceURL.flatMap(URL.init(string:))
        self.screenshotURLs = []
        self.aboutText = nil
    }

    @MainActor
    init(sourceApp: AltStoreSourceApp, sourceURL: URL, installedApp: LCAppModel?) {
        self.id = "\(sourceURL.absoluteString)#\(sourceApp.bundleIdentifier)"
        self.bundleIdentifier = sourceApp.bundleIdentifier
        self.fallbackDisplayName = installedApp?.displayName ?? sourceApp.name
        self.fallbackIconURL = sourceApp.iconURL
        self.targetRelativeBundlePath = installedApp?.appInfo.relativeBundlePath
        self.preferredSourceURL = installedApp?.appInfo.sourceURL.flatMap(URL.init(string:)) ?? sourceURL
        self.screenshotURLs = sourceApp.screenshots
        self.aboutText = sourceApp.description ?? sourceApp.subtitle
    }
}

private struct PendingDowngradeRequest: Equatable {
    let group: LCAppVersionGroup
    let offer: LCSourceVersionOffer
    let ignoreTargetGroup: LCAppVersionGroup?
}

struct LCAppVersionsView: View {
    let target: LCVersionHistoryTarget
    let isPresentedAsSheet: Bool

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var sharedModel: SharedModel
    @EnvironmentObject private var downloadManager: LCDownloadManager
    @ObservedObject private var sourcesVM = AltStoreSourcesViewModel.shared

    @State private var pendingDowngrade: PendingDowngradeRequest?
    @State private var expandedNotesGroupIDs: Set<String> = []

    private var liveInstalledApp: LCAppModel? {
        let allApps = sharedModel.isHiddenAppUnlocked
            ? (sharedModel.apps + sharedModel.hiddenApps)
            : sharedModel.apps
        if let relPath = target.targetRelativeBundlePath {
            // Never fall back to a different clone when opened for a specific bundle path.
            return allApps.first(where: { $0.appInfo.relativeBundlePath == relPath })
        }
        return allApps.first(where: {
            ($0.appInfo.bundleIdentifier() ?? "").caseInsensitiveCompare(target.bundleIdentifier) == .orderedSame
        })
    }

    private var displayName: String {
        liveInstalledApp?.displayName ?? target.fallbackDisplayName
    }

    private var isSecondaryLC: Bool {
        sharedModel.multiLCStatus == 2
    }

    private var versionGroups: [LCAppVersionGroup] {
        if let installed = liveInstalledApp {
            return sourcesVM.versionGroups(for: installed)
        }
        return sourcesVM.versionGroups(
            forBundleId: target.bundleIdentifier,
            preferredSourceURL: target.preferredSourceURL,
            installedApp: nil
        )
    }

    private var currentInstalledDisplayVersion: String? {
        liveInstalledApp?.appInfo.lcInstalledDisplayVersion
    }

    private var activeAppDownload: LCDownloadTaskItem? {
        let targetId = liveInstalledApp?.appInfo.relativeBundlePath ?? target.targetRelativeBundlePath
        if let targetId, let matched = downloadManager.activeTask(forTargetId: targetId) {
            return matched
        }
        return downloadManager.activeTask(forTargetId: target.bundleIdentifier)
    }

    var body: some View {
        Group {
            if isPresentedAsSheet {
                NavigationStack {
                    versionsContent
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("lc.common.close".loc) {
                                    dismiss()
                                }
                            }
                            refreshToolbarItem
                        }
                }
            } else {
                versionsContent
                    .toolbar {
                        refreshToolbarItem
                    }
            }
        }
        .onAppear {
            sourcesVM.loadSourcesIfNeeded()
        }
        .confirmationDialog(
            "Downgrade \(displayName)?",
            item: $pendingDowngrade,
            titleVisibility: .visible
        ) { request in
            Button("Downgrade to \(request.offer.displayVersion)", role: .destructive) {
                enqueue(offer: request.offer, ignoreUpdateKey: nil)
            }
            if let ignoreTarget = request.ignoreTargetGroup {
                Button("Downgrade & Ignore Updates up to \(ignoreTarget.displayVersion)") {
                    enqueue(offer: request.offer, ignoreUpdateKey: ignoreTarget.updateKey)
                }
            }
            Button("lc.common.cancel".loc, role: .cancel) {}
        } message: { request in
            Text("LiveContainer preserves your Data Container and settings, but version \(request.offer.displayVersion) may not be compatible with data saved by a newer version. Export Data or use a separate container first if unsure.")
        }
    }

    @ToolbarContentBuilder
    private var refreshToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            if sourcesVM.isRefreshingAll {
                ProgressView()
            } else {
                Button("lc.sources.refreshAll".loc, systemImage: "arrow.clockwise") {
                    Task { await sourcesVM.refreshAllSources() }
                }
            }
        }
    }

    private var versionsContent: some View {
        List {
            Section {
                LCVersionHeaderCard(
                    displayName: displayName,
                    bundleIdentifier: target.bundleIdentifier,
                    installedApp: liveInstalledApp,
                    fallbackIconURL: target.fallbackIconURL ?? versionGroups.first?.primaryOffer.appIconURL,
                    installedVersionDisplay: currentInstalledDisplayVersion,
                    ignoredUpdateVersion: liveInstalledApp?.appInfo.ignoredUpdateVersion,
                    onUnignore: {
                        if let app = liveInstalledApp {
                            sourcesVM.unignoreUpdate(for: app)
                        }
                    }
                )
            }

            if !target.screenshotURLs.isEmpty || !(target.aboutText?.isEmpty ?? true) {
                Section("Details") {
                    if let about = target.aboutText, !about.isEmpty {
                        Text(about)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if !target.screenshotURLs.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(Array(target.screenshotURLs.prefix(8)), id: \.self) { url in
                                    AsyncImage(url: url) { phase in
                                        switch phase {
                                        case .success(let image):
                                            image.resizable().scaledToFill()
                                        default:
                                            Color.secondary.opacity(0.12)
                                        }
                                    }
                                    .frame(width: 110, height: 220)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }

            if isSecondaryLC {
                Section {
                    Label(
                        "Installing or switching app versions is only available in the primary LiveContainer.",
                        systemImage: "info.circle"
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }

            if versionGroups.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("No Versions Found", systemImage: "clock.arrow.circlepath")
                    } description: {
                        Text("No enabled AltStore sources currently list \(target.bundleIdentifier).")
                    } actions: {
                        Button("lc.sources.refreshAll".loc) {
                            Task { await sourcesVM.refreshAllSources() }
                        }
                        .buttonStyle(.glass)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
            } else {
                Section {
                    ForEach(versionGroups) { group in
                        let matchingTask = group.offers.lazy.compactMap { downloadManager.activeTask(forURL: $0.downloadURL) }.first
                        LCVersionGroupRow(
                            group: group,
                            activeDownloadForGroup: matchingTask,
                            activeDownloadForApp: activeAppDownload,
                            isInstallDisabled: isSecondaryLC,
                            isNotesExpanded: expandedNotesGroupIDs.contains(group.id),
                            onToggleNotes: {
                                if expandedNotesGroupIDs.contains(group.id) {
                                    expandedNotesGroupIDs.remove(group.id)
                                } else {
                                    expandedNotesGroupIDs.insert(group.id)
                                }
                            },
                            onSelectOffer: { offer in
                                handleSelection(group: group, offer: offer)
                            },
                            onCancelDownload: { task in
                                downloadManager.cancel(task)
                            }
                        )
                    }
                } header: {
                    Text("Available Versions (\(versionGroups.count))")
                } footer: {
                    if liveInstalledApp != nil {
                        Text("Selecting an older version downgrades the app bundle while keeping your LiveContainer data folders, modules, and settings intact.")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Versions")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func handleSelection(group: LCAppVersionGroup, offer: LCSourceVersionOffer) {
        guard !isSecondaryLC else { return }
        if group.relation == .downgrade, liveInstalledApp != nil {
            // Pick the highest version newer than `offer` (preferring offer's source first if newer exists),
            // so "Downgrade & Ignore Updates" suppresses both same-source and cross-source update nags.
            let newerGroups = versionGroups.filter {
                LCVersionComparator.isNewer($0.version, build: $0.buildVersion, than: offer.version, build: offer.buildVersion)
            }
            let ignoreTarget = newerGroups.first
            pendingDowngrade = PendingDowngradeRequest(
                group: group,
                offer: offer,
                ignoreTargetGroup: ignoreTarget
            )
        } else {
            enqueue(offer: offer, ignoreUpdateKey: nil)
        }
    }

    private func enqueue(offer: LCSourceVersionOffer, ignoreUpdateKey: String?) {
        sourcesVM.enqueueVersionInstall(
            offer,
            targetApp: liveInstalledApp,
            ignoreUpdateKeyAfterInstall: ignoreUpdateKey
        )
    }
}

private struct LCVersionHeaderCard: View {
    let displayName: String
    let bundleIdentifier: String
    let installedApp: LCAppModel?
    let fallbackIconURL: URL?
    let installedVersionDisplay: String?
    let ignoredUpdateVersion: String?
    let onUnignore: () -> Void

    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) private var darkModeIcon = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                headerIcon
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text(displayName)
                        .font(.headline)
                        .lineLimit(1)
                    Text(bundleIdentifier)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let installedVersionDisplay {
                        Text("Installed: \(installedVersionDisplay)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Not installed")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let ignoredUpdateVersion, !ignoredUpdateVersion.isEmpty {
                let formattedIgnored = LCVersionComparator.formatIgnoredUpdateKey(ignoredUpdateVersion)
                HStack(spacing: 8) {
                    Image(systemName: "eye.slash.fill")
                        .foregroundStyle(.orange)
                    Text("Updates up to \(formattedIgnored) are ignored")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Unignore", action: onUnignore)
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var headerIcon: some View {
        if let appIcon = installedApp?.appInfo.iconIsDarkIcon(darkModeIcon) {
            Image(uiImage: appIcon)
                .resizable()
                .scaledToFill()
        } else if let fallbackIconURL {
            AsyncImage(url: fallbackIconURL) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFill()
                default:
                    Image("DefaultIcon").resizable().scaledToFill()
                }
            }
        } else {
            Image("DefaultIcon")
                .resizable()
                .scaledToFill()
        }
    }
}

private struct LCVersionGroupRow: View {
    let group: LCAppVersionGroup
    let activeDownloadForGroup: LCDownloadTaskItem?
    let activeDownloadForApp: LCDownloadTaskItem?
    let isInstallDisabled: Bool
    let isNotesExpanded: Bool
    let onToggleNotes: () -> Void
    let onSelectOffer: (LCSourceVersionOffer) -> Void
    let onCancelDownload: (LCDownloadTaskItem) -> Void

    private var matchingActiveTask: LCDownloadTaskItem? {
        if let direct = activeDownloadForGroup {
            return direct
        }
        if let appTask = activeDownloadForApp,
           group.offers.contains(where: { $0.downloadURL == appTask.url }) {
            return appTask
        }
        return nil
    }

    private var isAnotherVersionDownloading: Bool {
        activeDownloadForApp != nil && matchingActiveTask == nil
    }

    private var metadataParts: [String] {
        var parts: [String] = []
        if let date = group.bestReleaseDate {
            parts.append(date.formatted(date: .abbreviated, time: .omitted))
        }
        if let size = group.bestSize, size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        if let minOS = group.bestMinOSVersion {
            parts.append("iOS \(minOS)+")
        }
        if group.offers.count == 1 {
            parts.append(group.primaryOffer.sourceName)
        } else {
            parts.append("\(group.offers.count) sources")
        }
        return parts
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(group.displayVersion)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        LCVersionRelationBadge(
                            relation: group.relation,
                            isIgnoredUpdate: group.isIgnoredUpdate
                        )
                        if group.isBeta {
                            Text("lc.sources.badge.beta".loc.uppercased())
                                .font(.system(size: 9, weight: .heavy))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(.orange, in: .capsule)
                        }
                    }

                    if !metadataParts.isEmpty {
                        Text(metadataParts.joined(separator: " • "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 8)

                actionControl
            }

            if let notes = group.bestReleaseNotes, !notes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(Self.linkedMarkdown(notes))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(isNotesExpanded ? nil : 3)
                        .fixedSize(horizontal: false, vertical: true)

                    if notes.count > 120 || notes.contains("\n") {
                        Button(isNotesExpanded ? "Show Less" : "Show More", action: onToggleNotes)
                            .font(.caption2.weight(.semibold))
                            .buttonStyle(.borderless)
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Copy Download Link", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = group.primaryOffer.downloadURL.absoluteString
            }
        }
    }

    private static func linkedMarkdown(_ text: String) -> AttributedString {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return AttributedString(text)
        }
        let ns = text as NSString
        var replacements: [(NSRange, String)] = []
        detector.enumerateMatches(in: text, range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            guard let match, let url = match.url,
                  let raw = Range(match.range, in: text),
                  text[raw].hasPrefix("http") else { return }
            // Skip URLs already inside Markdown link syntax: [label](url) or [url](url).
            let before = text[..<raw.lowerBound]
            guard !before.hasSuffix("]("), !before.hasSuffix("["), !before.hasSuffix("(") else { return }
            replacements.append((match.range, "[\(url.absoluteString)](\(url.absoluteString))"))
        }
        var markdown = text
        for (range, replacement) in replacements.reversed() {
            if let swiftRange = Range(range, in: markdown) {
                markdown.replaceSubrange(swiftRange, with: replacement)
            }
        }
        return (try? AttributedString(markdown: markdown)) ?? AttributedString(text)
    }

    @ViewBuilder
    private var actionControl: some View {
        if let task = matchingActiveTask {
            if case .installing = task.state {
                ProgressView()
                    .controlSize(.small)
                    .padding(.horizontal, 8)
            } else {
                Button {
                    onCancelDownload(task)
                } label: {
                    HStack(spacing: 5) {
                        ProgressView(value: min(max(task.progress, 0.05), 1))
                            .progressViewStyle(.circular)
                            .controlSize(.mini)
                        Image(systemName: "xmark")
                            .font(.caption2.bold())
                    }
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
        } else if group.offers.count > 1 {
            multiSourceMenu
                .controlSize(.small)
                .disabled(isInstallDisabled || isAnotherVersionDownloading)
        } else {
            singleSourceButton
                .controlSize(.small)
                .disabled(isInstallDisabled || isAnotherVersionDownloading)
        }
    }

    @ViewBuilder
    private var multiSourceMenu: some View {
        let menu = Menu {
            ForEach(group.offers) { offer in
                Button {
                    onSelectOffer(offer)
                } label: {
                    if let size = offer.size, size > 0 {
                        Text("\(offer.sourceName) (\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)))")
                    } else {
                        Text(offer.sourceName)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(actionTitle)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
            }
        }
        if group.relation == .update {
            menu.buttonStyle(.glassProminent)
        } else {
            menu.buttonStyle(.glass)
        }
    }

    @ViewBuilder
    private var singleSourceButton: some View {
        if group.relation == .update {
            Button(actionTitle) {
                onSelectOffer(group.primaryOffer)
            }
            .buttonStyle(.glassProminent)
        } else {
            Button(actionTitle) {
                onSelectOffer(group.primaryOffer)
            }
            .buttonStyle(.glass)
        }
    }

    private var actionTitle: String {
        switch group.relation {
        case .update:
            return "lc.appBanner.update".loc
        case .installed:
            return "Reinstall"
        case .downgrade:
            return "Downgrade"
        case .available:
            return "lc.common.install".loc
        }
    }
}

private struct LCVersionRelationBadge: View {
    let relation: LCAppVersionRelation
    let isIgnoredUpdate: Bool

    var body: some View {
        switch relation {
        case .update:
            badge(isIgnoredUpdate ? "Ignored" : "Update", color: isIgnoredUpdate ? .gray : .blue)
        case .installed:
            badge("Installed", color: .green)
        case .downgrade:
            badge("Older", color: .orange)
        case .available:
            EmptyView()
        }
    }

    private func badge(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: .capsule)
    }
}

struct LCAppSettingsVersionRow: View {
    @ObservedObject var model: LCAppModel
    @EnvironmentObject private var sharedModel: SharedModel
    @ObservedObject private var sourcesVM = AltStoreSourcesViewModel.shared

    private var liveModel: LCAppModel {
        let allApps = sharedModel.isHiddenAppUnlocked
            ? (sharedModel.apps + sharedModel.hiddenApps)
            : sharedModel.apps
        if let relPath = model.appInfo.relativeBundlePath,
           let matched = allApps.first(where: { $0.appInfo.relativeBundlePath == relPath }) {
            return matched
        }
        return model
    }

    var body: some View {
        let currentModel = liveModel
        let updateCandidate = sourcesVM.updateCandidate(for: currentModel)
        let versionCount = sourcesVM.availableVersionCount(forBundleId: currentModel.bundleIdentifier)

        NavigationLink {
            LCAppVersionsView(
                target: LCVersionHistoryTarget(app: currentModel),
                isPresentedAsSheet: false
            )
        } label: {
            HStack(spacing: 8) {
                Text("Versions & Updates")
                Spacer()
                if let updateCandidate {
                    Text("→ \(updateCandidate.latestVersion.version)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(.blue, in: .capsule)
                } else {
                    let installed = currentModel.appInfo.lcInstalledDisplayVersion
                    Text(versionCount > 0 ? "\(installed) • \(versionCount)" : installed)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}
