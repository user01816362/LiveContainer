//
//  LCDumpCreateSheet.swift
//  LiveContainerSwiftUI
//
//  Modal sheet for creating a new organized binary dump from a fixed
//  target or any installed LiveContainer app with profile selection.
//

import SwiftUI
import UIKit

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
            VStack(spacing: 0) {
                if store.isDumping || isCreating {
                    LCDumpProgressBanner(
                        progress: store.activeProgress,
                        onCancel: isCreating ? { store.cancelActiveDump() } : nil
                    )
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 6)
                }

                List {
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
                }
                .listStyle(.insetGrouped)
            }
            .background {
                Color(.systemGroupedBackground)
                    .ignoresSafeArea()
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    Task { await startDump() }
                } label: {
                    Label(
                        isCreating ? "Creating Dump…" : "Create Organized Dump",
                        systemImage: "archivebox.fill"
                    )
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .buttonBorderShape(.capsule)
                .disabled(activeSource == nil || isCreating || store.isDumping)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background {
                    LinearGradient(
                        colors: [
                            Color(.systemGroupedBackground).opacity(0),
                            Color(.systemGroupedBackground).opacity(0.92)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .ignoresSafeArea(edges: .bottom)
                }
            }
            .interactiveDismissDisabled(isCreating)
            .navigationTitle("New Binary Dump")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(isCreating ? "Cancel Dump" : "Cancel") {
                        if isCreating {
                            store.cancelActiveDump()
                        } else {
                            dismiss()
                        }
                    }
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
        let model = DataManager.shared.model
        var apps = model.apps + model.arm32EmuApps
        if model.isHiddenAppUnlocked {
            apps += model.hiddenApps
        }
        var seenPaths = Set<String>()
        var sources: [LCDumpSourceTarget] = []
        sources.reserveCapacity(apps.count)
        for app in apps {
            guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
                continue
            }
            let url = URL(fileURLWithPath: bundlePath, isDirectory: true)
            let canonicalPath = url.standardizedFileURL.path
            guard seenPaths.insert(canonicalPath).inserted else {
                continue
            }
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
        } catch is CancellationError {
            return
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
