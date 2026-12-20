//
//  LCAgentWebSearchSettingsSection.swift
//  LiveContainerSwiftUI
//
//  Live web search provider configuration and credential management section.
//

import SwiftUI

// MARK: - Live Web Search Section

struct LCAgentWebSearchSection: View {
    private let mcpManager = LCMCPClientManager.shared

    @State private var draftConfig: LCWebSearchConfig = LCMCPClientManager.shared.webSearchConfig
    @State private var apiKeyInput: String = ""
    @State private var revealAPIKey: Bool = false
    @State private var hasStoredKey: Bool = false
    @State private var maskedKeyPreview: String? = nil
    @State private var showClearKeyConfirmation: Bool = false
    @State private var isTestingSearch: Bool = false
    @State private var testIsSuccess: Bool? = nil
    @State private var testSummary: String? = nil
    @State private var hasLoaded: Bool = false

    private var activeProvider: LCWebSearchProviderKind {
        draftConfig.provider
    }

    var body: some View {
        Section {
            Picker(selection: $draftConfig.provider) {
                ForEach(LCWebSearchProviderKind.allCases) { provider in
                    Text(provider.displayName).tag(provider)
                }
            } label: {
                Label("Search Provider", systemImage: "globe.americas.fill")
            }

            Stepper(value: $draftConfig.defaultMaxResults, in: 1...15) {
                LabeledContent("Default Max Results") {
                    Text("\(draftConfig.defaultMaxResults)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if activeProvider.requiresBaseURL {
                TextField("SearXNG Base URL (e.g. https://search.example.com)", text: $draftConfig.customBaseURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())
            }

            if activeProvider.requiresAPIKey || activeProvider.supportsOptionalAPIKey {
                HStack(spacing: 8) {
                    if revealAPIKey {
                        TextField(activeProvider.apiKeyPlaceholder, text: $apiKeyInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.subheadline.monospaced())
                    } else {
                        SecureField(
                            hasStoredKey ? "Enter new key to replace saved" : activeProvider.apiKeyPlaceholder,
                            text: $apiKeyInput
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                    }

                    Button {
                        revealAPIKey.toggle()
                    } label: {
                        Image(systemName: revealAPIKey ? "eye.slash" : "eye")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(revealAPIKey ? "Hide API key" : "Show API key")
                }

                HStack(spacing: 12) {
                    Button {
                        saveSearchAPIKey()
                    } label: {
                        Label("Save Key", systemImage: "key.fill")
                    }
                    .buttonStyle(.borderless)
                    .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Spacer()

                    if hasStoredKey {
                        Text(maskedKeyPreview ?? "Saved")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)

                        Button("Clear", role: .destructive) {
                            showClearKeyConfirmation = true
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                    }
                }
            }

            Button {
                runTestSearch()
            } label: {
                HStack {
                    if isTestingSearch {
                        ProgressView()
                            .controlSize(.small)
                        Text("Testing \(activeProvider.shortName) Search…")
                    } else {
                        Label("Test Search", systemImage: "magnifyingglass.circle.fill")
                    }
                }
            }
            .disabled(isTestingSearch)

            if let summary = testSummary, let isSuccess = testIsSuccess {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(isSuccess ? .green : .red)
                        .padding(.top, 1)
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(isSuccess ? AnyShapeStyle(.primary) : AnyShapeStyle(.red))
                        .lineLimit(4)
                }
            }
        } header: {
            Text("Live Web Search")
        } footer: {
            Text(activeProvider.descriptionText)
        }
        .confirmationDialog(
            "Clear \(activeProvider.shortName) API Key?",
            isPresented: $showClearKeyConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear API Key", role: .destructive) {
                LCAgentKeychain.deleteWebSearchAPIKey(for: activeProvider)
                apiKeyInput = ""
                refreshKeyStatus()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the saved \(activeProvider.shortName) search API key from the iOS Keychain.")
        }
        .onAppear {
            if !hasLoaded {
                draftConfig = mcpManager.webSearchConfig
                refreshKeyStatus()
                hasLoaded = true
            }
        }
        .onChange(of: draftConfig.provider) { _, _ in
            guard hasLoaded else { return }
            apiKeyInput = ""
            revealAPIKey = false
            testSummary = nil
            testIsSuccess = nil
            refreshKeyStatus()
            mcpManager.updateWebSearchConfig(draftConfig)
        }
        .onChange(of: draftConfig.defaultMaxResults) { _, _ in
            guard hasLoaded else { return }
            mcpManager.updateWebSearchConfig(draftConfig)
        }
        .onChange(of: draftConfig.customBaseURL) { _, _ in
            guard hasLoaded else { return }
            mcpManager.updateWebSearchConfig(draftConfig)
        }
    }

    private func refreshKeyStatus() {
        hasStoredKey = LCAgentKeychain.hasWebSearchAPIKey(for: activeProvider)
        maskedKeyPreview = LCAgentKeychain.maskedWebSearchAPIKeyPreview(for: activeProvider)
    }

    private func saveSearchAPIKey() {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try LCAgentKeychain.saveWebSearchAPIKey(trimmed, for: activeProvider)
            apiKeyInput = ""
            refreshKeyStatus()
            testIsSuccess = true
            testSummary = "Saved \(activeProvider.shortName) API key to Keychain."
        } catch {
            testIsSuccess = false
            testSummary = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
        }
    }

    private func runTestSearch() {
        mcpManager.updateWebSearchConfig(draftConfig)
        let liveKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let configSnapshot = draftConfig
        isTestingSearch = true
        testSummary = nil
        testIsSuccess = nil

        Task {
            let started = Date()
            let outcome = await LCAgentWebTools.performWebSearch(
                query: "Swift 6 structured concurrency",
                maxResults: 3,
                domain: nil,
                configOverride: configSnapshot,
                apiKeyOverride: liveKey.isEmpty ? nil : liveKey
            )
            let latencyMs = max(1, Int(Date().timeIntervalSince(started) * 1000))
            isTestingSearch = false
            testIsSuccess = !outcome.isError
            let firstLines = outcome.content
                .split(separator: "\n")
                .prefix(4)
                .joined(separator: "\n")
            if outcome.isError {
                testSummary = "\(firstLines) (\(latencyMs) ms)"
            } else {
                testSummary = "Success (\(latencyMs) ms):\n\(firstLines)"
            }
        }
    }
}
