//
//  LCPackageModulesSectionView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

struct LCPackageModulesSectionView: View {
    @Bindable var store: LCPackageEditorStore
    let onPickFromLiveContainer: () -> Void
    let onPickFromFiles: () -> Void

    var body: some View {
        List {
            Section {
                Button(action: onPickFromLiveContainer) {
                    Label("Add from LiveContainer Modules", systemImage: "folder.badge.plus")
                }
                Button(action: onPickFromFiles) {
                    Label("Import .dylib / .framework / .deb / .zip", systemImage: "doc.badge.plus")
                }
                if store.session.mode == .standaloneExport && store.activeAppModulesCount > 0 {
                    Button {
                        Task { await store.addAppActiveModules() }
                    } label: {
                        Label("Add App's Active Modules (\(store.activeAppModulesCount))", systemImage: "wand.and.stars")
                    }
                }
            }

            if store.queuedModules.isEmpty {
                Section {
                    ContentUnavailableView(
                        "No Modules Queued",
                        systemImage: "syringe",
                        description: Text("Add .dylib, .framework, or .deb packages to inject them via @rpath into Frameworks/.")
                    )
                }
            } else {
                Section {
                    ForEach($store.queuedModules) { $module in
                        moduleRow(module: $module)
                    }
                    .onDelete { offsets in
                        store.removeModules(at: offsets)
                    }
                } header: {
                    Text("Queued Payloads (\(store.queuedModules.count))")
                } footer: {
                    Text("All modules are embedded safely inside Frameworks/ with @rpath install names and automatic Substrate/ElleKit remapping. Original module files are never modified.")
                }
            }
        }
        .navigationTitle("Modules to Inject")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func moduleRow(module: Binding<LCPackageQueuedModule>) -> some View {
        let item = module.wrappedValue
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.displayName)
                            .font(.subheadline.weight(.semibold))
                        Text(item.kind.badgeText)
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.tint.opacity(0.14), in: Capsule())
                            .foregroundStyle(.tint)
                    }
                    Text("\(item.sourceLabel) · \(item.payloadCount) binary · \(item.formattedSize)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(role: .destructive) {
                    store.removeModule(id: item.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.subheadline)
                }
                .buttonStyle(.borderless)
            }

            if !item.hasValidArm64Slice {
                Label("Missing arm64/arm64e slice — may fail on device.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if item.needsElleKit {
                Label("Requires Substrate -> will link embedded ElleKit", systemImage: "checkmark.shield")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
            if !item.unresolvedDependencies.isEmpty {
                Label("Unbundled external libs: \(item.unresolvedDependencies.joined(separator: ", "))", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Toggle("Weak Link (LC_LOAD_WEAK_DYLIB)", isOn: module.weakLink)
                .font(.caption)

            if store.hasRemainingExtensions {
                Toggle("Also Inject into App Extensions (.appex)", isOn: module.injectIntoExtensions)
                    .font(.caption)
            }
        }
        .padding(.vertical, 4)
    }
}

struct LCLiveContainerModulePickerSheet: View {
    @Environment(\.dismiss) private var dismiss

    let appModuleFolder: String?
    let alreadySelectedURLs: Set<String>
    let onSelect: ([URL], String) -> Void

    @State private var sections: [LCLiveContainerModuleSection] = []
    @State private var selectedPaths: Set<String> = []
    @State private var isLoading = true
    @State private var searchText = ""

    private var filteredSections: [LCLiveContainerModuleSection] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sections }
        return sections.compactMap { section in
            if section.title.localizedCaseInsensitiveContains(query) {
                return section
            }
            let matchingURLs = section.urls.filter {
                LCModuleFormatDetector.strippedDisabledSuffix($0.lastPathComponent)
                    .localizedCaseInsensitiveContains(query)
            }
            guard !matchingURLs.isEmpty else { return nil }
            return LCLiveContainerModuleSection(
                folderPath: section.folderPath,
                title: section.title,
                isAppFolder: section.isAppFolder,
                urls: matchingURLs
            )
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if !isLoading {
                    ForEach(filteredSections) { section in
                        Section(section.title) {
                            ForEach(section.urls, id: \.path) { url in
                                let stdPath = url.standardizedFileURL.path
                                let isAlreadyQueued = alreadySelectedURLs.contains(stdPath)
                                let isSelected = selectedPaths.contains(stdPath)
                                let rawName = url.lastPathComponent
                                let isDisabledInLC = rawName.lowercased().hasSuffix(".disabled")
                                let cleanName = LCModuleFormatDetector.strippedDisabledSuffix(rawName)

                                Button {
                                    if isAlreadyQueued { return }
                                    if isSelected {
                                        selectedPaths.remove(stdPath)
                                    } else {
                                        selectedPaths.insert(stdPath)
                                    }
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: (isAlreadyQueued || isSelected) ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(isAlreadyQueued ? AnyShapeStyle(.secondary) : (isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary)))
                                        Text(cleanName)
                                            .foregroundStyle(isAlreadyQueued ? .secondary : .primary)
                                        Spacer()
                                        if isDisabledInLC {
                                            Text("Disabled")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.orange.opacity(0.14), in: Capsule())
                                                .foregroundStyle(.orange)
                                        }
                                        if isAlreadyQueued {
                                            Text("Added")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .disabled(isAlreadyQueued)
                            }
                        }
                    }
                }
            }
            .overlay {
                if isLoading {
                    ProgressView("Scanning LiveContainer Modules…")
                } else if sections.isEmpty {
                    ContentUnavailableView(
                        "No LiveContainer Modules Found",
                        systemImage: "folder",
                        description: Text("Import .dylib, .framework, or .deb files in Modules Management or pick directly from Files.")
                    )
                } else if filteredSections.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                }
            }
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Search modules"
            )
            .navigationTitle("LiveContainer Modules")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.cancel".loc) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add (\(selectedPaths.count))") {
                        let chosen = sections.flatMap(\.urls).filter { selectedPaths.contains($0.standardizedFileURL.path) }
                        if !chosen.isEmpty {
                            onSelect(chosen, "LiveContainer Modules")
                        }
                        dismiss()
                    }
                    .disabled(selectedPaths.isEmpty)
                }
            }
            .task {
                isLoading = true
                let folder = appModuleFolder
                sections = (try? await lcRunOffMain {
                    LCModuleDependencyResolver.discoverLiveContainerModules(appModuleFolder: folder)
                }) ?? []
                isLoading = false
            }
        }
    }
}
