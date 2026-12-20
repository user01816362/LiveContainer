//
//  LCAgentModelPickerSheet.swift
//  LiveContainerSwiftUI
//
//  Smart auto-fetching searchable model picker sheet with modality filters.
//

import SwiftUI

// MARK: - Smart Auto-Fetching Searchable Model Picker Sheet

struct LCAgentModelPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let manager = LCAgentSessionManager.shared

    let config: LCAgentProviderConfig
    let credentialOverride: LCAgentCredentialOverride?
    let selectedModelID: String
    let onSelect: (String) -> Void

    @State private var searchText = ""
    @State private var modalityFilter: LCAgentModelModalityFilter = .all

    private var providerModels: [LCAgentModelOption] {
        let fetched = manager.availableModels.filter { $0.provider == config.activeProvider }
        return fetched.isEmpty ? config.activeProvider.fallbackModels : fetched
    }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredModels: [LCAgentModelOption] {
        providerModels.filter { model in
            guard modalityFilter.matches(model) else { return false }
            guard !trimmedSearch.isEmpty else { return true }
            return model.displayName.localizedCaseInsensitiveContains(trimmedSearch)
                || model.id.localizedCaseInsensitiveContains(trimmedSearch)
        }
    }

    private var hasExactModelMatch: Bool {
        guard !trimmedSearch.isEmpty else { return true }
        return providerModels.contains { $0.id.caseInsensitiveCompare(trimmedSearch) == .orderedSame }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                LCAgentModelModalityFilterBar(
                    selectedFilter: $modalityFilter,
                    models: providerModels
                )

                Divider()

                List {
                // Status header
                Section {
                    if manager.isLoadingModels {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Fetching models from \(config.activeProvider.displayName)…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else if manager.isUsingFallbackModels {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .center, spacing: 10) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Built-in Default Models")
                                        .font(.caption.weight(.semibold))
                                    Text(manager.modelFetchError ?? "Live model catalog could not be fetched.")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 6)
                                Button("Retry") {
                                    Task {
                                        await manager.refreshModels(
                                            configOverride: config,
                                            credentialOverride: credentialOverride,
                                            force: true
                                        )
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }

                            VStack(alignment: .leading, spacing: 8) {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Built-in Default Models")
                                            .font(.caption.weight(.semibold))
                                        Text(manager.modelFetchError ?? "Live model catalog could not be fetched.")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Button("Retry") {
                                    Task {
                                        await manager.refreshModels(
                                            configOverride: config,
                                            credentialOverride: credentialOverride,
                                            force: true
                                        )
                                    }
                                }
                                .buttonStyle(.bordered)
                                .buttonSizing(.flexible)
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .accessibilityHidden(true)
                            Text("^[\(providerModels.count) live model](inflect: true)")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            if let fetchedAt = manager.lastModelsFetchedAt {
                                Text(LCAgentDisplayHelpers.formatTimeOnly(fetchedAt))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                // Custom model ID action row when search query has no exact match
                if !trimmedSearch.isEmpty && !hasExactModelMatch {
                    Section {
                        Button {
                            onSelect(trimmedSearch)
                            dismiss()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(.tint)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Use \"\(trimmedSearch)\" as custom model ID")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text("Select this exact model identifier for \(config.activeProvider.displayName)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section {
                    if filteredModels.isEmpty && !manager.isLoadingModels {
                        if modalityFilter != .all && trimmedSearch.isEmpty {
                            ContentUnavailableView {
                                Label("No \(modalityFilter.title) Models", systemImage: modalityFilter.systemImage ?? "sparkles")
                            } description: {
                                Text("No models from \(config.activeProvider.displayName) match the \(modalityFilter.title) filter.")
                            } actions: {
                                Button("Show All Models") {
                                    modalityFilter = .all
                                }
                                .buttonStyle(.bordered)
                            }
                            .listRowBackground(Color.clear)
                        } else {
                            ContentUnavailableView.search(text: searchText)
                                .listRowBackground(Color.clear)
                        }
                    } else {
                        ForEach(filteredModels) { model in
                            LCAgentModelPickerRow(
                                model: model,
                                isSelected: model.id == selectedModelID,
                                onSelect: {
                                    onSelect(model.id)
                                    dismiss()
                                }
                            )
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            }
            .navigationTitle("\(config.activeProvider.displayName) Models")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Filter or enter custom model ID")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task {
                            await manager.refreshModels(
                                configOverride: config,
                                credentialOverride: credentialOverride,
                                force: true
                            )
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(manager.isLoadingModels)
                    .accessibilityLabel("Refresh Models")
                }
            }
            .task(id: config.modelCatalogCacheKey) {
                await manager.refreshModels(
                    configOverride: config,
                    credentialOverride: credentialOverride,
                    force: false
                )
            }
        }
    }
}
