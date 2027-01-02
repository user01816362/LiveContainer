//
//  ManageSourcesSheet.swift
//  LiveContainerSwiftUI
//
//  Source management sheet, source app banner card, and cached icon view.
//

import SwiftUI
import UIKit

struct ManageSourcesSheet: View {
    @ObservedObject var viewModel: AltStoreSourcesViewModel
    @Binding var isPresented: Bool
    let onAdd: (String) async -> Bool

    @State private var manualSourceValue = ""
    @State private var isAddingManual = false
    @State private var sourcePendingRemoval: AltStoreSourcesViewModel.SourceItem?
    @State private var sourceToEdit: AltStoreSourcesViewModel.SourceItem?
    @State private var editedSourceURL = ""
    @State private var editError: String?
    @State private var sourceToast: String?
    @FocusState private var isManualFieldFocused: Bool

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if viewModel.sources.isEmpty {
                        Text("lc.sources.empty".loc)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(viewModel.sources, id: \.id) { item in
                            HStack(alignment: .top, spacing: 12) {
                                SourceIconView(url: resolvedIconURL(for: item), pointSize: 36)
                                    .frame(width: 36, height: 36)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.displayName)
                                        .bold()
                                    Text(item.url.absoluteString)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                            }
                            .contextMenu {
                                Button("lc.sources.copySource".loc, systemImage: "doc.on.doc") {
                                    copySource(item)
                                }
                                Button("lc.sources.editSource".loc, systemImage: "pencil") {
                                    editedSourceURL = item.url.absoluteString
                                    sourceToEdit = item
                                }
                                Button("lc.sources.refresh".loc, systemImage: "arrow.clockwise") {
                                    Task { await viewModel.refreshSource(item) }
                                }
                            }
                            .swipeActions(edge: .leading) {
                                Button {
                                    copySource(item)
                                } label: {
                                    Label("lc.sources.copySource".loc, systemImage: "doc.on.doc")
                                }
                                .tint(.blue)
                                Button {
                                    editedSourceURL = item.url.absoluteString
                                    sourceToEdit = item
                                } label: {
                                    Label("lc.sources.editSource".loc, systemImage: "pencil")
                                }
                                .tint(.orange)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    sourcePendingRemoval = item
                                } label: {
                                    Label("lc.sources.removeSource".loc, systemImage: "trash")
                                }
                            }
                        }
                    }
                } header: {
                    Text("lc.sources.manage.current".loc)
                }

                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        TextField("https://example.com/source.json", text: $manualSourceValue)
                            .textContentType(.URL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .focused($isManualFieldFocused)

                        Button {
                            attemptManualAdd()
                        } label: {
                            if isAddingManual {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                            } else {
                                Text("lc.sources.addSource".loc)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(manualSourceValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isAddingManual)
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("lc.sources.manage.manual".loc)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("lc.sources.addSource".loc)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.close".loc) {
                        isPresented = false
                    }
                }
            }
        }
        .confirmationDialog(
            "lc.sources.removeConfirmation.title".loc,
            isPresented: Binding<Bool>(
                get: { sourcePendingRemoval != nil },
                set: { if !$0 { sourcePendingRemoval = nil } }
            ),
            presenting: sourcePendingRemoval
        ) { item in
            Button("lc.common.remove".loc, role: .destructive) {
                viewModel.removeSource(item)
                sourcePendingRemoval = nil
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                sourcePendingRemoval = nil
            }
        } message: { item in
            Text("lc.sources.removeConfirmation.message %@".localizeWithFormat(item.displayName))
        }
        .alert("lc.sources.editSource".loc, isPresented: Binding<Bool>(
            get: { sourceToEdit != nil },
            set: { if !$0 { sourceToEdit = nil; editError = nil } }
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
                editError = nil
                Task {
                    if let error = await viewModel.replaceSource(target, with: newValue) {
                        editError = error
                    } else {
                        sourceToast = "lc.sources.sourceUpdated".loc
                    }
                }
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                sourceToEdit = nil
                editError = nil
            }
        }
        .alert("lc.common.error".loc, isPresented: Binding<Bool>(
            get: { editError != nil },
            set: { if !$0 { editError = nil } }
        )) {
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: {
            Text(editError ?? "")
        }
        .lcToast(message: $sourceToast)
    }

    private func copySource(_ item: AltStoreSourcesViewModel.SourceItem) {
        UIPasteboard.general.string = item.url.absoluteString
        sourceToast = "lc.sources.sourceCopied".loc
    }

    private func resolvedIconURL(for item: AltStoreSourcesViewModel.SourceItem) -> URL? {
        if let icon = item.primaryIconURL {
            return icon
        }
        return viewModel.sources.first(where: { $0.url == item.url })?.primaryIconURL
    }

    private func attemptManualAdd() {
        let trimmed = manualSourceValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isAddingManual else { return }
        isAddingManual = true
        Task {
            let success = await onAdd(trimmed)
            if success {
                manualSourceValue = ""
                isManualFieldFocused = false
            }
            isAddingManual = false
        }
    }
}

struct LCSourceAppBanner: View {
    let app: AltStoreSourceApp
    let source: AltStoreSource
    let sourceURL: URL
    let installedApp: LCAppModel?
    let updateCandidate: LCAppUpdateCandidate?
    let installAction: (AltStoreSourceApp) -> Void
    let versionsAction: (AltStoreSourceApp) -> Void

    @ObservedObject private var sourcesVM = AltStoreSourcesViewModel.shared
    @EnvironmentObject private var downloadManager: LCDownloadManager
    @AppStorage("dynamicColors", store: LCUtils.appGroupUserDefault) private var dynamicColors = true
    @Environment(\.colorScheme) var colorScheme

    private var primaryColor: Color {
        guard dynamicColors else { return Color("FontColor") }
        return app.tintColor ?? source.tintColor ?? Color("FontColor")
    }

    private var textColor: Color {
        _ = colorScheme == .dark
        let color = dynamicColors ? primaryColor : Color("FontColor")
        return color.readableTextColor()
    }

    private var backgroundColor: Color {
        dynamicColors ? primaryColor.opacity(0.5) : Color("AppBannerBG")
    }

    private var metadataText: String {
        guard let latest = app.latestVersion else {
            return app.bundleIdentifier
        }
        let versionPart: String
        if let build = latest.buildVersion, !build.isEmpty {
            versionPart = "\(latest.version) (\(build))"
        } else {
            versionPart = latest.version
        }
        let osPart = latest.minOSVersion.flatMap { $0.isEmpty ? nil : "iOS \($0)+" }
        let count = sourcesVM.availableVersionCount(forBundleId: app.bundleIdentifier)
        var parts = [versionPart]
        if let osPart { parts.append(osPart) }
        if count > 1 { parts.append("\(count) versions") }
        parts.append(app.bundleIdentifier)
        return parts.joined(separator: " • ")
    }

    private var subtitleText: String {
        if let subtitle = app.subtitle, !subtitle.isEmpty {
            return subtitle
        }
        return app.developerName ?? ""
    }

    var body: some View {
        let activeTask = app.latestVersion.flatMap { downloadManager.activeTask(forURL: $0.downloadURL) }
            ?? installedApp?.appInfo.relativeBundlePath.flatMap { downloadManager.activeTask(forTargetId: $0) }
            ?? downloadManager.activeTask(forTargetId: app.bundleIdentifier)
        let latestIsOlderThanInstalled: Bool = {
            guard let installedApp, let latest = app.latestVersion else { return false }
            return LCVersionComparator.compare(
                latest.version,
                build: latest.buildVersion,
                to: installedApp.appInfo.lcInstalledMarketingVersion,
                build: installedApp.appInfo.lcInstalledBuildVersion
            ) == .orderedAscending
        }()

        HStack {
            HStack(alignment: .center, spacing: 12) {
                SourceIconView(url: app.iconURL, pointSize: 60)
                    .frame(width: 60, height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(app.name)
                            .font(.system(size: 16)).bold()
                            .lineLimit(1)
                        if app.isBeta {
                            LCStatusPill(
                                text: "BETA",
                                tint: .orange,
                                font: .system(size: 9, weight: .heavy),
                                horizontalPadding: 6,
                                verticalPadding: 3
                            )
                        }
                    }
                    Text(metadataText)
                        .font(.system(size: 12))
                        .foregroundStyle(textColor)
                        .lineLimit(1)
                    if !subtitleText.isEmpty {
                        Text(subtitleText)
                            .font(.system(size: 11))
                            .foregroundStyle(textColor)
                            .lineLimit(1)
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                versionsAction(app)
            }
            Spacer()

            if let activeTask {
                if case .installing = activeTask.state {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.horizontal, 12)
                } else {
                    LCSourceDownloadProgressButton(task: activeTask)
                }
            } else if updateCandidate != nil {
                Button {
                    installAction(app)
                } label: {
                    Text("lc.appBanner.update".loc)
                        .lineLimit(1)
                        .fixedSize()
                }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
            } else if installedApp != nil {
                if latestIsOlderThanInstalled {
                    Button {
                        versionsAction(app)
                    } label: {
                        Text("Versions")
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                } else {
                    Button {
                        installAction(app)
                    } label: {
                        Text("Reinstall")
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
            } else {
                Button {
                    installAction(app)
                } label: {
                    Text("lc.common.install".loc)
                        .lineLimit(1)
                        .fixedSize()
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
        }
        .padding()
        .frame(minHeight: 84)
        .background {
            RoundedRectangle(cornerSize: CGSize(width: 22, height: 22))
                .fill(backgroundColor)
        }
        .contextMenu {
            Button("All Versions…", systemImage: "clock.arrow.circlepath") {
                versionsAction(app)
            }
            if !latestIsOlderThanInstalled {
                Button(updateCandidate != nil ? "lc.appBanner.update".loc : "lc.common.install".loc, systemImage: "arrow.down.circle") {
                    installAction(app)
                }
            }
        }
    }
}

private struct LCSourceDownloadProgressButton: View {
    @EnvironmentObject private var downloadManager: LCDownloadManager
    let task: LCDownloadTaskItem

    var body: some View {
        let progress = downloadManager.progressStore.progress(for: task.id)
        Button {
            downloadManager.cancel(task)
        } label: {
            HStack(spacing: 6) {
                ProgressView(value: min(max(progress, 0.05), 1))
                    .progressViewStyle(.circular)
                    .controlSize(.mini)
                Image(systemName: "xmark")
                    .font(.caption.bold())
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
        }
        .buttonStyle(.glass)
    }
}

struct SourceIconView: View {
    let url: URL?
    var pointSize: CGFloat = 60

    @Environment(\.displayScale) private var displayScale
    @State private var loadedImage: UIImage?
    @State private var loadedKey: String?

    private var maxPixelSize: Int {
        max(32, Int((pointSize * max(displayScale, 1)).rounded()))
    }

    private var currentKey: String? {
        url.map { LCSourceIconCache.shared.cacheKey(for: $0, maxPixelSize: maxPixelSize) }
    }

    private var displayedImage: UIImage? {
        guard let url, let key = currentKey else { return nil }
        if loadedKey == key, let loadedImage {
            return loadedImage
        }
        return LCSourceIconCache.shared.cachedImage(for: url, maxPixelSize: maxPixelSize)
    }

    var body: some View {
        Group {
            if let image = displayedImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholder
            }
        }
        .task(id: currentKey) {
            guard let url, let key = currentKey else {
                loadedImage = nil
                loadedKey = nil
                return
            }
            if let cached = LCSourceIconCache.shared.cachedImage(for: url, maxPixelSize: maxPixelSize) {
                loadedImage = cached
                loadedKey = key
                return
            }
            let image = await LCSourceIconCache.shared.loadImage(for: url, maxPixelSize: maxPixelSize)
            guard !Task.isCancelled, currentKey == key else { return }
            loadedImage = image
            loadedKey = key
        }
    }

    private var placeholder: some View {
        Image("DefaultIcon")
            .resizable()
            .scaledToFill()
    }
}
