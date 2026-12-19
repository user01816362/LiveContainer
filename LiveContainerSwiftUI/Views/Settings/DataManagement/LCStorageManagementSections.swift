import SwiftUI

private enum LCStorageSummaryCategory {
    case appBundle
    case containers
    case appGroup
    case modules
    case dumps
    case temporaryFiles
    case other
}

private struct LCStorageSummaryDisplayItem: Identifiable {
    let category: LCStorageSummaryCategory
    let size: Int64

    var id: LCStorageSummaryCategory { category }

    var title: String {
        switch category {
        case .appBundle:
            return "lc.storage.appBundle".loc
        case .containers:
            return "lc.storage.containers".loc
        case .appGroup:
            return "lc.storage.appGroupData".loc
        case .modules:
            return "lc.storage.modules".loc
        case .dumps:
            return "Binary Dumps"
        case .temporaryFiles:
            return "lc.storage.temporaryFiles".loc
        case .other:
            return "lc.storage.other".loc
        }
    }

    var color: Color {
        switch category {
        case .appBundle:
            return .blue
        case .containers:
            return .green
        case .appGroup:
            return .purple
        case .modules:
            return .pink
        case .dumps:
            return .indigo
        case .temporaryFiles:
            return .orange
        case .other:
            return .gray
        }
    }
}

private struct LCStorageSummaryBarView: View {
    let items: [LCStorageSummaryDisplayItem]

    private var totalSize: Int64 {
        items.reduce(0) { $0 + $1.size }
    }

    var body: some View {
        if totalSize > 0 {
            GeometryReader { geometry in
                let widths = segmentWidths(totalWidth: geometry.size.width)
                HStack(spacing: 2) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        Rectangle()
                            .fill(item.color)
                            .frame(width: widths[index])
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .frame(height: 12)
            .accessibilityHidden(true)
        }
    }

    private func segmentWidths(totalWidth: CGFloat) -> [CGFloat] {
        guard totalSize > 0, !items.isEmpty else { return [] }

        let spacing: CGFloat = 2
        let totalSpacing = max(0, CGFloat(items.count - 1) * spacing)
        let availableWidth = max(0, totalWidth - totalSpacing)
        let minWidth: CGFloat = min(4, availableWidth / CGFloat(items.count))
        let reserved = minWidth * CGFloat(items.count)
        let extraWidth = max(0, availableWidth - reserved)

        return items.map { item in
            minWidth + extraWidth * CGFloat(item.size) / CGFloat(totalSize)
        }
    }
}

struct LCStorageSummarySection: View {
    let breakdown: LCStorageBreakdown?
    let isCalculating: Bool
    let errorInfo: String?

    var body: some View {
        Section("lc.storage.totalStorage".loc) {
            VStack(alignment: .leading, spacing: 12) {
                if isCalculating && breakdown == nil {
                    HStack {
                        Spacer()
                        ProgressView("lc.storage.calculating".loc)
                            .controlSize(.regular)
                        Spacer()
                    }
                }

                if let breakdown {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(formatStorageSize(breakdown.totalSize))
                                .font(.title2)
                                .fontWeight(.semibold)
                            Text("Used by LiveContainer")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 8)

                        if let deviceFree = breakdown.deviceAvailableBytes {
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(formatStorageSize(deviceFree))
                                    .font(.headline)
                                    .foregroundStyle(.secondary)
                                Text("Device Free")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if let errorInfo {
                    Text(errorInfo)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                if breakdown != nil {
                    let displayItems = self.displayItems

                    if !displayItems.isEmpty {
                        LCStorageSummaryBarView(items: displayItems)
                            .padding(.top, 2)
                    }

                    VStack(spacing: 0) {
                        ForEach(displayItems) { item in
                            storageRow(title: item.title, size: item.size, color: item.color)
                        }
                    }
                    .padding(.top, 4)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var displayItems: [LCStorageSummaryDisplayItem] {
        guard let breakdown else {
            return []
        }

        var items: [LCStorageSummaryDisplayItem] = []

        if breakdown.appBundleSize > 0 {
            items.append(LCStorageSummaryDisplayItem(category: .appBundle, size: breakdown.appBundleSize))
        }
        if breakdown.containersSize > 0 {
            items.append(LCStorageSummaryDisplayItem(category: .containers, size: breakdown.containersSize))
        }
        if breakdown.temporaryFilesSize > 0 {
            items.append(LCStorageSummaryDisplayItem(category: .temporaryFiles, size: breakdown.temporaryFilesSize))
        }
        if breakdown.appGroupSize > 0 {
            items.append(LCStorageSummaryDisplayItem(category: .appGroup, size: breakdown.appGroupSize))
        }
        if breakdown.modulesSize > 0 {
            items.append(LCStorageSummaryDisplayItem(category: .modules, size: breakdown.modulesSize))
        }
        if breakdown.dumpsSize > 0 {
            items.append(LCStorageSummaryDisplayItem(category: .dumps, size: breakdown.dumpsSize))
        }
        if breakdown.otherSize > 0 {
            items.append(LCStorageSummaryDisplayItem(category: .other, size: breakdown.otherSize))
        }

        return items
    }

    @ViewBuilder
    private func storageRow(title: String, size: Int64, color: Color?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(color ?? .clear)
                    .frame(width: 8, height: 8)
                    .opacity(color == nil ? 0 : 1)
                    .accessibilityHidden(true)

                Text(title)
            }

            Spacer(minLength: 12)

            Text(formatStorageSize(size))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 4)
    }
}

struct LCInstalledAppsSection: View {
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) var darkModeIcon = false
    let breakdown: LCStorageBreakdown?
    let onStorageChanged: @MainActor () async -> Void

    private var hasExternalOrBuiltInLegendItems: Bool {
        guard let breakdown else { return false }
        return breakdown.appItems.contains { item in
            item.appModel.appInfo is BuiltInSideStoreAppInfo
                || item.containerDetails.contains(where: \.isExternalContainer)
        }
    }

    var body: some View {
        Section {
            content
        } header: {
            Text("lc.storage.installedApps".loc)
        } footer: {
            if hasExternalOrBuiltInLegendItems {
                Text("Sizes shown with strikethrough or an \"External\" badge live outside LiveContainer's private sandbox (external folder bookmarks or Built-in SideStore's embedded framework) and are excluded from LiveContainer's total.")
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let breakdown {
            if breakdown.appItems.isEmpty {
                Text("lc.storage.noAppStorageData".loc)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(breakdown.appItems, id: \.id) { appItem in
                    appRow(appItem)
                }
            }
        }
    }

    private func appRow(_ appItem: LCAppStorageItem) -> some View {
        let hasExternal = appItem.containerDetails.contains(where: \.isExternalContainer)
        let isBuiltIn = appItem.appModel.appInfo is BuiltInSideStoreAppInfo

        return NavigationLink {
            LCAppStorageDetailView(
                appItem: appItem,
                onStorageChanged: onStorageChanged
            )
        } label: {
            HStack(spacing: 12) {
                IconImageView(icon: appItem.appModel.appInfo.iconIsDarkIcon(darkModeIcon))
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(appItem.appModel.displayName)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if isBuiltIn {
                            storageBadge("Built-in", tint: .secondary)
                        } else if hasExternal {
                            storageBadge("External", tint: .orange)
                        }
                    }

                    if let lastUsedAt = appItem.appModel.appInfo.lastLaunched {
                        Text("lc.appList.sort.lastLaunched".loc + ": \(formatStorageDate(lastUsedAt))")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else if appItem.reclaimableCacheBytes > 0 {
                        Text("Reclaimable: \(formatStorageSize(appItem.reclaimableCacheBytes))")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                Text(formatStorageSize(appItem.totalSize))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct LCAppStorageSummaryHeaderView: View {
    let appItem: LCAppStorageItem

    @ScaledMetric(relativeTo: .title) private var iconSize: CGFloat = 58
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) var darkModeIcon = false

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            IconImageView(icon: appItem.appModel.appInfo.iconIsDarkIcon(darkModeIcon))
                .frame(width: iconSize, height: iconSize)

            VStack(alignment: .leading) {
                Text(appItem.appModel.displayName)
                    .font(.headline)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                Text(appItem.appModel.version)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if let bundleIdentifier = appItem.appModel.appInfo.bundleIdentifier() {
                    Text(bundleIdentifier)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding([.leading], 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
    }
}

private struct LCAppStorageDetailView: View {
    let appItem: LCAppStorageItem
    let onStorageChanged: @MainActor () async -> Void

    @State private var reclaimableBytes: Int64 = 0
    @State private var documentsAndDataBytes: Int64 = 0
    @State private var isCleaning = false
    @State private var autoCleanEnabled = false
    @State private var didInitializeState = false
    @State private var resultAlertShown = false
    @State private var resultAlertMessage = ""

    private var isBuiltInSideStore: Bool {
        appItem.appModel.appInfo is BuiltInSideStoreAppInfo
    }

    private var hasExternalContainers: Bool {
        appItem.containerDetails.contains(where: \.isExternalContainer)
    }

    var body: some View {
        Form {
            Section {
                LCAppStorageSummaryHeaderView(appItem: appItem)

                if let bundleSize = appItem.bundleSize {
                    HStack(spacing: 12) {
                        HStack(spacing: 6) {
                            Text("App Size")
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if isBuiltInSideStore {
                                storageBadge("Built-in", tint: .secondary)
                            }
                        }

                        Spacer(minLength: 12)

                        Text(formatStorageSize(bundleSize))
                            .strikethrough(isBuiltInSideStore)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                HStack(spacing: 12) {
                    Text("Documents & Data")
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 12)

                    Text(formatStorageSize(didInitializeState ? documentsAndDataBytes : appItem.containersSize))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                HStack(spacing: 12) {
                    Text("Cache & Temp (Reclaimable)")
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 12)

                    Text(formatStorageSize(didInitializeState ? reclaimableBytes : appItem.reclaimableCacheBytes))
                        .foregroundStyle((didInitializeState ? reclaimableBytes : appItem.reclaimableCacheBytes) > 0 ? Color.orange : Color.secondary)
                        .lineLimit(1)
                }
            } footer: {
                if isBuiltInSideStore {
                    Text("Built-in SideStore's app bundle is embedded inside LiveContainer and excluded from LiveContainer's app bundle total.")
                }
            }

            Section {
                Button {
                    Task { await cleanAppCache() }
                } label: {
                    HStack {
                        Label("Clean Cache & Temp", systemImage: "eraser.line.dashed")
                        Spacer()
                        if isCleaning {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            let bytes = didInitializeState ? reclaimableBytes : appItem.reclaimableCacheBytes
                            Text(formatStorageSize(bytes))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(isCleaning)

                if !isBuiltInSideStore {
                    Toggle("Auto-Clean Cache on Launch", isOn: $autoCleanEnabled)
                        .onChange(of: autoCleanEnabled) { _, newValue in
                            if appItem.appModel.uiAutoCleanCacheOnLaunch != newValue {
                                appItem.appModel.uiAutoCleanCacheOnLaunch = newValue
                            }
                        }
                }
            } footer: {
                Text("Safely clears temporary files, caches, snapshots, and WebKit disk cache for non-running containers without deleting logins or user data.")
            }

            if !appItem.containerDetails.isEmpty {
                Section {
                    ForEach(appItem.containerDetails, id: \.id) { container in
                        appContainerRow(container)
                    }
                } header: {
                    Text("lc.storage.containers".loc)
                } footer: {
                    if hasExternalContainers {
                        Text("Containers marked \"External\" with strikethrough size are stored outside LiveContainer via a folder bookmark and are excluded from LiveContainer's total.")
                    }
                }
            }
        }
        .navigationTitle(appItem.appModel.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !didInitializeState {
                reclaimableBytes = appItem.reclaimableCacheBytes
                documentsAndDataBytes = appItem.containersSize
                autoCleanEnabled = appItem.appModel.uiAutoCleanCacheOnLaunch
                didInitializeState = true
            }
        }
        .alert("Cache Cleaned", isPresented: $resultAlertShown) {
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: {
            Text(resultAlertMessage)
        }
    }

    private func cleanAppCache() async {
        guard !isCleaning else { return }
        isCleaning = true
        defer { isCleaning = false }

        let summary = await LCCacheCleaner.cleanApp(appItem.appModel, includeIconCache: false)
        reclaimableBytes = await LCCacheCleaner.estimateReclaimableBytes(for: appItem.appModel)
        documentsAndDataBytes = max(0, documentsAndDataBytes - summary.bytesFreed)
        resultAlertMessage = lcFormatCleanSummary(summary)
        resultAlertShown = true
        await onStorageChanged()
    }
}

struct LCDeepCleanSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var sharedModel: SharedModel

    let onCompleted: @MainActor (LCCleanSummary) async -> Void

    @State private var options = LCDeepCleanOptions()
    @State private var estimates: LCDeepCleanEstimates?
    @State private var isEstimating = false
    @State private var isCleaning = false
    @State private var confirmPresented = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    deepCleanToggleRow(
                        title: "User-Managed Assets",
                        subtitle: "Removes com.apple.UserManagedAssets.* caches. Apps will re-download offline packs or models as needed.",
                        detail: estimates.map { LCAppStorageSizeStore.formatBytes($0.userManagedAssetsBytes) },
                        isOn: $options.includeUserManagedAssets
                    )

                    deepCleanToggleRow(
                        title: "WebKit Site Data",
                        subtitle: "Clears cookies, localStorage, and IndexedDB for non-running apps. May sign you out of embedded webviews.",
                        detail: estimates.map { "\($0.webKitStoreCount) store(s)" },
                        isOn: $options.includeWebKitSiteData
                    )

                    deepCleanToggleRow(
                        title: "Studio Module Cache",
                        subtitle: "Clears cached Clang/Swift module artifacts in StudioModuleCache. Next Studio build will rebuild them.",
                        detail: estimates.map { LCAppStorageSizeStore.formatBytes($0.studioModuleCacheBytes) },
                        isOn: $options.includeStudioModuleCache
                    )

                    deepCleanToggleRow(
                        title: "Rebuild App Icon Caches",
                        subtitle: "Removes cached light/dark app icon PNGs and Built-in SideStore icon cache. Icons regenerate automatically.",
                        detail: estimates.map { LCAppStorageSizeStore.formatBytes($0.appIconCachesBytes) },
                        isOn: $options.includeAppIconCaches
                    )

                    if sharedModel.multiLCStatus != 2 {
                        deepCleanToggleRow(
                            title: "Unused Containers & Orphan Temp",
                            subtitle: "Permanently deletes unbound data folders in Data/Application along with orphaned temp and export directories.",
                            detail: estimates.map { est in
                                let sizeStr = LCAppStorageSizeStore.formatBytes(est.unusedContainersAndOrphanTempBytes)
                                return est.unusedContainersCount > 0
                                    ? "\(est.unusedContainersCount) folder(s) · \(sizeStr)"
                                    : sizeStr
                            },
                            isOn: $options.includeUnusedContainersAndOrphanTemp
                        )
                    }
                } header: {
                    Text("Opt-in Deep Clean")
                } footer: {
                    if isEstimating && estimates == nil {
                        Text("Calculating reclaimable deep-clean sizes…")
                    } else {
                        Text("Running containers are always skipped. Selected items cannot be recovered once removed.")
                    }
                }

                Section {
                    Button(role: .destructive) {
                        confirmPresented = true
                    } label: {
                        HStack {
                            Spacer()
                            if isCleaning {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Cleaning…")
                            } else {
                                Text("Run Deep Clean")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(!options.hasAnySelection || isCleaning)
                }
            }
            .navigationTitle("Deep Clean")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.cancel".loc) {
                        dismiss()
                    }
                    .disabled(isCleaning)
                }
            }
            .task {
                await loadEstimates()
            }
            .alert("Confirm Deep Clean", isPresented: $confirmPresented) {
                Button("Clean Selected", role: .destructive) {
                    Task { await runDeepClean() }
                }
                Button("lc.common.cancel".loc, role: .cancel) {}
            } message: {
                Text("Proceed with cleaning the selected deep-clean categories? Some options may clear saved web sessions or unused containers.")
            }
        }
    }

    @ViewBuilder
    private func deepCleanToggleRow(
        title: String,
        subtitle: String,
        detail: String?,
        isOn: Binding<Bool>
    ) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(title)
                    if let detail {
                        Spacer(minLength: 4)
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        }
    }

    private func loadEstimates() async {
        guard !isEstimating else { return }
        isEstimating = true
        defer { isEstimating = false }
        estimates = await LCCacheCleaner.estimateDeepCleanBytes(sharedModel: sharedModel)
    }

    private func runDeepClean() async {
        guard !isCleaning else { return }
        isCleaning = true
        defer { isCleaning = false }

        let summary = await LCCacheCleaner.cleanDeep(options: options, sharedModel: sharedModel)
        await onCompleted(summary)
        dismiss()
    }
}

private func appContainerRow(_ container: LCAppStorageContainerItem) -> some View {
    HStack(spacing: 12) {
        HStack(spacing: 6) {
            Text(container.name)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)

            if container.isExternalContainer {
                storageBadge("External", tint: .orange)
            }
        }

        Spacer(minLength: 12)

        Text(formatStorageSize(container.size))
            .strikethrough(container.isExternalContainer)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
    .padding(.vertical, 2)
}

@ViewBuilder
private func storageBadge(_ text: String, tint: Color) -> some View {
    Text(text)
        .font(.caption2)
        .fontWeight(.medium)
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background {
            Capsule(style: .continuous)
                .fill(tint.opacity(0.14))
        }
}

func lcFormatCleanSummary(_ summary: LCCleanSummary) -> String {
    var parts: [String] = []
    if summary.itemsRemoved > 0 || summary.bytesFreed > 0 {
        parts.append("Freed \(LCAppStorageSizeStore.formatBytes(summary.bytesFreed)) across \(summary.itemsRemoved) item(s).")
    } else {
        parts.append("Already clean (0 items removed).")
    }
    if !summary.skippedRunningContainers.isEmpty {
        let skippedList = summary.skippedRunningContainers.prefix(3).joined(separator: ", ")
        let extra = summary.skippedRunningContainers.count > 3 ? " +\(summary.skippedRunningContainers.count - 3) more" : ""
        parts.append("Skipped \(summary.skippedRunningContainers.count) running container(s): \(skippedList)\(extra).")
    }
    if !summary.warnings.isEmpty {
        parts.append("\(summary.warnings.count) warning(s): \(summary.warnings.first ?? "")")
    }
    return parts.joined(separator: "\n")
}

private func formatStorageDate(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateStyle = .short
    formatter.timeStyle = .none
    return formatter.string(from: date)
}

private func formatStorageSize(_ size: Int64) -> String {
    LCAppStorageSizeStore.formatBytes(size)
}
