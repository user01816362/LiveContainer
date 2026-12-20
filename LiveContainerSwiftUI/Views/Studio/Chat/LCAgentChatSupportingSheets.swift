//
//  LCAgentChatSupportingSheets.swift
//  LiveContainerSwiftUI
//
//  Quick in-chat model/provider switcher sheet, edit & resend message sheet,
//  and binary dump context picker sheet.
//

import SwiftUI
import UIKit

// MARK: - Quick In-Chat Model & Provider Switcher Sheet

struct LCAgentQuickModelSwitcherSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let manager = LCAgentSessionManager.shared

    let onOpenFullSettings: () -> Void

    private struct ProviderCatalogState: Equatable {
        let models: [LCAgentModelOption]
        let isFallback: Bool
        let errorMessage: String?
        let fetchedAt: Date?
        let isLoading: Bool
    }

    private struct FetchTrigger: Equatable {
        let provider: LCAgentProviderKind
        let refreshNonce: Int
    }

    @State private var selectedProvider: LCAgentProviderKind = LCAgentSessionManager.shared.config.activeProvider
    @State private var searchText = ""
    @State private var modalityFilter: LCAgentModelModalityFilter = .all
    @State private var catalogByProvider: [LCAgentProviderKind: ProviderCatalogState] = [:]
    @State private var refreshNonce = 0
    @State private var forceRefreshPending = false

    private func previewConfig(for provider: LCAgentProviderKind) -> LCAgentProviderConfig {
        var cfg = manager.config
        cfg.activeProvider = provider
        return cfg
    }

    private var activeCatalogState: ProviderCatalogState {
        if let local = catalogByProvider[selectedProvider] {
            return local
        }
        if selectedProvider == manager.config.activeProvider {
            let matching = manager.availableModels.filter { $0.provider == selectedProvider }
            if !matching.isEmpty && !manager.isUsingFallbackModels {
                return ProviderCatalogState(
                    models: matching,
                    isFallback: false,
                    errorMessage: manager.modelFetchError,
                    fetchedAt: manager.lastModelsFetchedAt,
                    isLoading: manager.isLoadingModels
                )
            }
            return ProviderCatalogState(
                models: matching.isEmpty ? selectedProvider.fallbackModels : matching,
                isFallback: true,
                errorMessage: manager.modelFetchError,
                fetchedAt: nil,
                isLoading: manager.isLoadingModels
            )
        }
        return ProviderCatalogState(
            models: selectedProvider.fallbackModels,
            isFallback: true,
            errorMessage: nil,
            fetchedAt: nil,
            isLoading: true
        )
    }

    private var providerModels: [LCAgentModelOption] {
        let models = activeCatalogState.models
        return models.isEmpty ? selectedProvider.fallbackModels : models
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

    private var currentSelectedModelID: String {
        if selectedProvider == manager.config.activeProvider {
            return manager.config.selectedModelID
        }
        return previewConfig(for: selectedProvider).selectedModelID
    }

    var body: some View {
        let state = activeCatalogState

        NavigationStack {
            VStack(spacing: 0) {
                // Horizontal provider chips with cached credential status dots
                ScrollViewReader { providerProxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(LCAgentProviderKind.allCases) { provider in
                                let isChosen = provider == selectedProvider
                                let hasCreds = manager.hasCredentials(for: provider)

                                Button {
                                    selectedProvider = provider
                                } label: {
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(hasCreds ? Color.green : Color.orange)
                                            .frame(width: 7, height: 7)
                                            .accessibilityHidden(true)
                                        Image(systemName: provider.systemImage)
                                            .font(.caption.weight(.semibold))
                                            .accessibilityHidden(true)
                                        Text(provider.displayName)
                                            .font(.caption.weight(.semibold))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(isChosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 44)
                                    .background {
                                        Capsule()
                                            .fill(isChosen ? Color.accentColor.opacity(0.16) : Color(uiColor: .secondarySystemGroupedBackground))
                                    }
                                    .overlay {
                                        Capsule()
                                            .strokeBorder(
                                                isChosen ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08),
                                                lineWidth: 0.9
                                            )
                                    }
                                    .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .id(provider)
                                .accessibilityLabel("\(provider.displayName), \(hasCreds ? "configured" : "needs configuration")")
                                .accessibilityAddTraits(isChosen ? .isSelected : [])
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }
                    .scrollIndicators(.hidden)
                    .onAppear {
                        providerProxy.scrollTo(selectedProvider, anchor: .center)
                    }
                    .onChange(of: selectedProvider) { _, newProvider in
                        if reduceMotion {
                            providerProxy.scrollTo(newProvider, anchor: .center)
                        } else {
                            withAnimation(.snappy(duration: 0.22)) {
                                providerProxy.scrollTo(newProvider, anchor: .center)
                            }
                        }
                    }
                }

                Divider()

                LCAgentModelModalityFilterBar(
                    selectedFilter: $modalityFilter,
                    models: providerModels
                )

                List {
                    // Live / Fallback status header (strictly scoped to selectedProvider)
                    Section {
                        if state.isLoading {
                            HStack(spacing: 10) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Fetching models from \(selectedProvider.displayName)…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else if state.isFallback {
                            ViewThatFits(in: .horizontal) {
                                HStack(alignment: .center, spacing: 10) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Showing Built-in Defaults")
                                            .font(.caption.weight(.semibold))
                                        Text(state.errorMessage ?? "Configure credentials or retry to load live models.")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer(minLength: 6)
                                    Button("Retry") {
                                        triggerForceRefresh()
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
                                            Text("Showing Built-in Defaults")
                                                .font(.caption.weight(.semibold))
                                            Text(state.errorMessage ?? "Configure credentials or retry to load live models.")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    Button("Retry") {
                                        triggerForceRefresh()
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
                                if let fetchedAt = state.fetchedAt {
                                    Text(LCAgentDisplayHelpers.formatTimeOnly(fetchedAt))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    // Custom query option when no exact match
                    if !trimmedSearch.isEmpty && !hasExactModelMatch {
                        Section {
                            Button {
                                manager.selectProviderAndModel(provider: selectedProvider, modelID: trimmedSearch)
                                dismiss()
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "plus.circle.fill")
                                        .foregroundStyle(.tint)
                                        .accessibilityHidden(true)
                                    Text("Use \"\(trimmedSearch)\" as custom model ID")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Section {
                        if filteredModels.isEmpty && !state.isLoading {
                            if modalityFilter != .all && trimmedSearch.isEmpty {
                                ContentUnavailableView {
                                    Label("No \(modalityFilter.title) Models", systemImage: modalityFilter.systemImage ?? "sparkles")
                                } description: {
                                    Text("No models from \(selectedProvider.displayName) match the \(modalityFilter.title) filter.")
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
                                    isSelected: model.id == currentSelectedModelID && selectedProvider == manager.config.activeProvider,
                                    onSelect: {
                                        manager.selectProviderAndModel(provider: selectedProvider, modelID: model.id)
                                        dismiss()
                                    }
                                )
                            }
                        }
                    }

                    Section {
                        Button(action: onOpenFullSettings) {
                            HStack(spacing: 10) {
                                Image(systemName: "slider.horizontal.3")
                                    .foregroundStyle(.tint)
                                Text("Provider & Auth Settings…")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listStyle(.insetGrouped)
            }
            .navigationTitle("Switch Model")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Search or type custom model ID")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        triggerForceRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(state.isLoading)
                    .accessibilityLabel("Refresh Models")
                }
            }
            .task(id: FetchTrigger(provider: selectedProvider, refreshNonce: refreshNonce)) {
                let shouldForce = forceRefreshPending
                forceRefreshPending = false
                await loadCatalog(for: selectedProvider, force: shouldForce)
            }
        }
    }

    private func triggerForceRefresh() {
        forceRefreshPending = true
        refreshNonce &+= 1
    }

    private func loadCatalog(for provider: LCAgentProviderKind, force: Bool) async {
        // Reuse fresh local live catalog unless force-refreshed
        if !force,
           let existing = catalogByProvider[provider],
           !existing.isFallback,
           !existing.models.isEmpty,
           let fetchedAt = existing.fetchedAt,
           Date().timeIntervalSince(fetchedAt) < 300 {
            return
        }

        // Seed from manager's active catalog cache without clobbering manager state
        if !force,
           provider == manager.config.activeProvider,
           !manager.isUsingFallbackModels,
           let fetchedAt = manager.lastModelsFetchedAt,
           Date().timeIntervalSince(fetchedAt) < 300 {
            let matching = manager.availableModels.filter { $0.provider == provider }
            if !matching.isEmpty {
                catalogByProvider[provider] = ProviderCatalogState(
                    models: matching,
                    isFallback: false,
                    errorMessage: nil,
                    fetchedAt: fetchedAt,
                    isLoading: false
                )
                return
            }
        }

        let prior = catalogByProvider[provider]
        let targetConfig = previewConfig(for: provider)
        catalogByProvider[provider] = ProviderCatalogState(
            models: prior?.models ?? provider.fallbackModels,
            isFallback: prior?.isFallback ?? true,
            errorMessage: nil,
            fetchedAt: prior?.fetchedAt,
            isLoading: true
        )

        do {
            let result = try await LCAgentLLMClient.fetchModelCatalog(config: targetConfig)
            guard !Task.isCancelled else { return }

            if !result.isFallback && !result.models.isEmpty {
                catalogByProvider[provider] = ProviderCatalogState(
                    models: result.models,
                    isFallback: false,
                    errorMessage: nil,
                    fetchedAt: result.fetchedAt,
                    isLoading: false
                )
                // Persists to disk cache and only updates manager.availableModels when matching active provider
                manager.applyFetchedModels(result.models, for: targetConfig)
            } else {
                catalogByProvider[provider] = ProviderCatalogState(
                    models: result.models.isEmpty ? provider.fallbackModels : result.models,
                    isFallback: true,
                    errorMessage: result.fetchError,
                    fetchedAt: nil,
                    isLoading: false
                )
            }
        } catch is CancellationError {
            if let current = catalogByProvider[provider], current.isLoading {
                catalogByProvider[provider] = ProviderCatalogState(
                    models: current.models,
                    isFallback: current.isFallback,
                    errorMessage: current.errorMessage,
                    fetchedAt: current.fetchedAt,
                    isLoading: false
                )
            }
        } catch LCAgentError.cancelled {
            if let current = catalogByProvider[provider], current.isLoading {
                catalogByProvider[provider] = ProviderCatalogState(
                    models: current.models,
                    isFallback: current.isFallback,
                    errorMessage: current.errorMessage,
                    fetchedAt: current.fetchedAt,
                    isLoading: false
                )
            }
        } catch {
            guard !Task.isCancelled else { return }
            catalogByProvider[provider] = ProviderCatalogState(
                models: provider.fallbackModels,
                isFallback: true,
                errorMessage: error.localizedDescription,
                fetchedAt: nil,
                isLoading: false
            )
        }
    }
}

// MARK: - Edit & Resend Sheet

struct LCAgentEditMessageSheet: View {
    @Environment(\.dismiss) private var dismiss

    let initialText: String
    let onSubmit: (String) -> Void

    @State private var draftText = ""

    private var trimmedDraft: String {
        draftText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("Editing this message will resend it from this point in the conversation.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)

                TextEditor(text: $draftText)
                    .font(.body)
                    .padding(10)
                    .scrollContentBackground(.hidden)
                    .background {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color(uiColor: .secondarySystemGroupedBackground))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
            }
            .navigationTitle("Edit & Resend")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Resend") {
                        onSubmit(trimmedDraft)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(trimmedDraft.isEmpty)
                }
            }
            .onAppear {
                draftText = initialText
            }
        }
    }
}

// MARK: - Dump Picker Sheet for Context Attachment

struct LCAgentDumpContextPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let dumpStore = LCDumpStore.shared
    let onSelect: (LCDumpIndexEntry) -> Void

    var body: some View {
        NavigationStack {
            List {
                if dumpStore.entries.isEmpty {
                    ContentUnavailableView(
                        "No Saved Dumps",
                        systemImage: "cpu",
                        description: Text("Switch to the Dumps tab in Studio to create an organized binary dump first.")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(dumpStore.entries, id: \.dumpId) { entry in
                        Button {
                            onSelect(entry)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.displayName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                HStack(spacing: 6) {
                                    if !entry.bundleIdentifier.isEmpty {
                                        Text(entry.bundleIdentifier)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Text("·")
                                    Text("\(entry.totalObjCClasses) ObjC / \(entry.totalSwiftTypes) Swift")
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Attach Binary Dump")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task {
                if dumpStore.entries.isEmpty {
                    await dumpStore.reloadIndex()
                }
            }
        }
    }
}
