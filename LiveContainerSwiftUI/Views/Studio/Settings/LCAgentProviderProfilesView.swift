//  LCAgentProviderProfilesView.swift
//  LiveContainerSwiftUI
//
//  Named, isolated provider profiles: the same provider kind can hold multiple
//  accounts/endpoints with separate Keychain keys, models and headers.

import SwiftUI

struct LCAgentProviderProfilesView: View {
    let onSelect: (LCAgentProviderConfig) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = LCAgentProviderProfileStore.shared
    @State private var editing: LCAgentProviderProfile?
    @State private var newProfileKind: LCAgentProviderKind = .custom
    @State private var showingNewKindPicker = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(LCAgentProviderKind.allCases, id: \.self) { kind in
                    let matches = store.profiles.filter { $0.kind == kind }
                    if !matches.isEmpty {
                        Section(kind.displayName) {
                            ForEach(matches) { profile in
                                Button {
                                    if let config = store.select(id: profile.id) {
                                        onSelect(config)
                                    }
                                } label: {
                                    LCAgentProfileRow(
                                        profile: profile,
                                        active: profile.id == store.activeProfileID
                                    )
                                }
                                .buttonStyle(.plain)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button("lc.agent.profiles.edit".loc) {
                                        editing = profile
                                    }
                                    if !profile.isBuiltin {
                                        Button("lc.agent.profiles.delete".loc, role: .destructive) {
                                            if let config = store.delete(id: profile.id) {
                                                onSelect(config)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("lc.agent.profiles.title".loc)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.store.close".loc) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("lc.agent.profiles.add".loc, systemImage: "plus") {
                        showingNewKindPicker = true
                    }
                }
            }
            .sheet(item: $editing) { profile in
                LCAgentProviderProfileEditor(profile: profile,
                    onSave: { saved in
                        store.upsert(saved)
                        if saved.id == store.activeProfileID, let config = store.select(id: saved.id) {
                            onSelect(config)
                        }
                    },
                    onDelete: { config in
                        if let config { onSelect(config) }
                    }
                )
            }
            .sheet(isPresented: $showingNewKindPicker) {
                LCAgentNewProfileKindSheet { kind in
                    newProfileKind = kind
                    let profile = LCAgentProviderProfile.make(
                        label: kind == .custom ? "Custom" : kind.displayName,
                        kind: kind
                    )
                    store.upsert(profile)
                    if let config = store.select(id: profile.id) {
                        onSelect(config)
                    }
                    showingNewKindPicker = false
                    editing = profile
                }
            }
        }
    }
}

private struct LCAgentProfileRow: View {
    let profile: LCAgentProviderProfile
    let active: Bool

    private var keyPreview: String? {
        var config = LCAgentProviderConfig()
        config.activeProvider = profile.kind
        config.activeProfileID = profile.id
        return LCAgentKeychain.maskedAPIKeyPreview(for: config)
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: active ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(active ? .green : .secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(profile.displayName).font(.headline)
                Text([keyPreview ?? "lc.agent.profiles.noKey".loc, profile.modelID]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if profile.kind == .custom {
                Image(systemName: "server.rack").foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
    }
}

private struct LCAgentNewProfileKindSheet: View {
    let onCreate: (LCAgentProviderKind) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(LCAgentProviderKind.allCases, id: \.self) { kind in
                Button {
                    onCreate(kind)
                } label: {
                    HStack {
                        Image(systemName: kind.systemImage)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(kind.displayName)
                    }
                }
            }
            .navigationTitle("lc.agent.profiles.chooseKind".loc)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.store.cancel".loc) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct LCAgentProviderProfileEditor: View {
    @State private var draft: LCAgentProviderProfile
    @State private var apiKeyInput = ""
    @State private var showKey = false
    @State private var confirmDelete = false
    let onSave: (LCAgentProviderProfile) -> Void
    let onDelete: (LCAgentProviderConfig?) -> Void
    @Environment(\.dismiss) private var dismiss

    init(
        profile: LCAgentProviderProfile,
        onSave: @escaping (LCAgentProviderProfile) -> Void,
        onDelete: @escaping (LCAgentProviderConfig?) -> Void
    ) {
        _draft = State(initialValue: profile)
        self.onSave = onSave
        self.onDelete = onDelete
    }

    private var config: LCAgentProviderConfig {
        var config = LCAgentProviderConfig()
        config.activeProvider = draft.kind
        config.activeProfileID = draft.id
        return config
    }

    private var keychainPreview: String? {
        LCAgentKeychain.maskedAPIKeyPreview(for: config)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("lc.agent.profiles.identity".loc) {
                    TextField("lc.agent.profiles.label".loc, text: $draft.label)
                    Picker("lc.agent.profiles.kind".loc, selection: $draft.kind) {
                        ForEach(LCAgentProviderKind.allCases, id: \.self) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                }

                if draft.kind == .custom || draft.kind == .azureOpenAI {
                    Section("lc.agent.profiles.endpoint".loc) {
                        TextField("lc.agent.profiles.baseURL".loc, text: $draft.baseURL, axis: .vertical)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                        if let message = LCAgentEndpointValidator.validationMessage(for: draft.baseURL) {
                            Text(message).font(.caption).foregroundStyle(.red)
                        }
                    }
                }

                if draft.kind == .custom {
                    Section("lc.agent.profiles.wire".loc) {
                        Picker("lc.agent.profiles.wireFormat".loc, selection: $draft.wireFormat) {
                            ForEach(LCAgentWireFormat.allCases, id: \.self) { format in
                                Text(format.displayName).tag(format)
                            }
                        }
                    }
                }

                if draft.authMode.requiresSecret {
                    Section("lc.agent.profiles.credential".loc) {
                        if let preview = keychainPreview {
                            Text("lc.agent.profiles.storedKey %@".localizeWithFormat(preview))
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Group {
                            if showKey {
                                TextField("lc.agent.profiles.apiKey".loc, text: $apiKeyInput)
                            } else {
                                SecureField("lc.agent.profiles.apiKey".loc, text: $apiKeyInput)
                            }
                        }
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        Button("lc.agent.profiles.saveKey".loc) {
                            let cleaned = LCAgentKeychain.sanitizeSecret(apiKeyInput)
                            guard !cleaned.isEmpty else { return }
                            try? LCAgentKeychain.saveAPIKey(cleaned, for: config)
                            apiKeyInput = ""
                            showKey = false
                        }
                        .disabled(apiKeyInput.isEmpty)
                        Button(showKey ? "lc.agent.profiles.hideKey".loc : "lc.agent.profiles.showKey".loc) {
                            showKey.toggle()
                        }
                        if keychainPreview != nil {
                            Button("lc.agent.profiles.clearKey".loc, role: .destructive) {
                                LCAgentKeychain.deleteAPIKey(for: config)
                            }
                        }
                    }
                }

                Section("lc.agent.profiles.model".loc) {
                    TextField("lc.agent.profiles.modelID".loc, text: $draft.modelID)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                }

                if !draft.isBuiltin {
                    Section {
                        Button("lc.agent.profiles.delete".loc, role: .destructive) {
                            confirmDelete = true
                        }
                    }
                }
            }
            .navigationTitle(draft.displayName)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.store.cancel".loc) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("lc.agent.profiles.save".loc) {
                        let cleaned = LCAgentKeychain.sanitizeSecret(apiKeyInput)
                        if !cleaned.isEmpty {
                            try? LCAgentKeychain.saveAPIKey(cleaned, for: config)
                        }
                        onSave(draft)
                        dismiss()
                    }
                }
            }
            .alert("lc.agent.profiles.deleteConfirm".loc, isPresented: $confirmDelete) {
                Button("lc.store.cancel".loc, role: .cancel) {}
                Button("lc.agent.profiles.delete".loc, role: .destructive) {
                    onDelete(LCAgentProviderProfileStore.shared.delete(id: draft.id))
                    dismiss()
                }
            }
        }
    }
}
