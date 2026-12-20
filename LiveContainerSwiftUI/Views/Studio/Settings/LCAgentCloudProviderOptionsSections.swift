//
//  LCAgentCloudProviderOptionsSections.swift
//  LiveContainerSwiftUI
//
//  AWS Bedrock, Azure OpenAI, OpenAI options, Anthropic options, and collapsible extra HTTP headers sections.
//

import SwiftUI

// MARK: - AWS Bedrock Endpoint & Auth Section

struct LCAgentAWSBedrockSection: View {
    @Binding var awsRegion: String
    @Binding var awsAuthMode: LCAgentAuthMode
    @Binding var apiKeyInput: String
    @Binding var revealAPIKey: Bool
    @Binding var awsAccessKeyIDInput: String
    @Binding var awsSecretAccessKeyInput: String
    @Binding var awsSessionTokenInput: String
    @Binding var revealAWSSecretKey: Bool
    @Binding var revealAWSSessionToken: Bool

    let hasStoredKey: Bool
    let maskedKeyPreview: String?
    let hasStoredAWSCredentials: Bool
    let maskedAWSAccessKeyPreview: String?
    let isTestingConnection: Bool
    let connectionSuccess: Bool?
    let connectionMessage: String?
    let connectionLatencyMs: Int?
    let connectionUsedFallback: Bool

    let onRegionPresetSelected: () -> Void
    let onSaveBearerKey: () -> Void
    let onRequestClearBearerKey: () -> Void
    let onSaveAWSKeys: () -> Void
    let onRequestClearAWSKeys: () -> Void
    let onTestConnection: () -> Void

    private static let commonRegions: [(id: String, label: String)] = [
        ("us-east-1", "us-east-1 · N. Virginia"),
        ("us-west-2", "us-west-2 · Oregon"),
        ("us-east-2", "us-east-2 · Ohio"),
        ("eu-west-1", "eu-west-1 · Ireland"),
        ("eu-central-1", "eu-central-1 · Frankfurt"),
        ("ap-northeast-1", "ap-northeast-1 · Tokyo"),
        ("ap-southeast-1", "ap-southeast-1 · Singapore"),
        ("ap-south-1", "ap-south-1 · Mumbai")
    ]

    private var sanitizedAPIKey: String {
        LCAgentKeychain.sanitizeSecret(apiKeyInput)
    }

    private var sanitizedAccessKeyID: String {
        LCAgentKeychain.sanitizeSecret(awsAccessKeyIDInput)
    }

    private var sanitizedSecretAccessKey: String {
        LCAgentKeychain.sanitizeSecret(awsSecretAccessKeyInput)
    }

    private var canSaveAWSKeys: Bool {
        !sanitizedAccessKeyID.isEmpty && !sanitizedSecretAccessKey.isEmpty
    }

    private var canTestConnection: Bool {
        guard !isTestingConnection else { return false }
        if awsAuthMode == .awsSigV4 {
            return hasStoredAWSCredentials || canSaveAWSKeys
        }
        return hasStoredKey || !sanitizedAPIKey.isEmpty
    }

    private var regionPresetBinding: Binding<String> {
        Binding(
            get: {
                let normalized = awsRegion.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if Self.commonRegions.contains(where: { $0.id == normalized }) {
                    return normalized
                }
                return "__custom__"
            },
            set: { newValue in
                if newValue != "__custom__" {
                    awsRegion = newValue
                    onRegionPresetSelected()
                }
            }
        )
    }

    var body: some View {
        Section {
            Picker("AWS Region", selection: regionPresetBinding) {
                ForEach(Self.commonRegions, id: \.id) { region in
                    Text(region.label).tag(region.id)
                }
                Text("Custom Region").tag("__custom__")
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Region ID")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("us-east-1", text: $awsRegion)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())
                    .accessibilityLabel("AWS Region Identifier")
            }

            Picker("Authentication", selection: $awsAuthMode) {
                ForEach(LCAgentAuthMode.awsBedrockCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            switch awsAuthMode {
            case .awsSigV4:
                awsSigV4Rows
            case .bearer, .none, .xAPIKey, .customHeader, .oauthPKCE:
                bedrockBearerKeyRows
            }

            Button(action: onTestConnection) {
                HStack(spacing: 8) {
                    if isTestingConnection {
                        ProgressView()
                            .controlSize(.small)
                        Text("Testing Connection & Fetching Models…")
                    } else {
                        Label("Test Connection & Fetch Models", systemImage: "bolt.horizontal.circle.fill")
                            .fontWeight(.semibold)
                    }
                }
                .frame(minHeight: 44)
            }
            .disabled(!canTestConnection)

            if let connectionMessage, let connectionSuccess {
                LCAgentConnectionStatusBannerView(
                    isSuccess: connectionSuccess,
                    message: connectionMessage,
                    latencyMs: connectionLatencyMs,
                    usedFallback: connectionUsedFallback
                )
            }
        } header: {
            Text("AWS Bedrock")
        } footer: {
            if awsAuthMode == .awsSigV4 {
                Text("Signed on-device with AWS4-HMAC-SHA256 (service: bedrock).")
            } else {
                Text("Uses Amazon Bedrock API Keys (Authorization: Bearer) — no SigV4 required.")
            }
        }
    }

    @ViewBuilder
    private var bedrockBearerKeyRows: some View {
        LabeledContent("Keychain Status") {
            if hasStoredKey {
                LCAgentBadgePill(
                    maskedKeyPreview ?? "Key Stored",
                    systemImage: "lock.fill",
                    tint: .green
                )
            } else {
                LCAgentBadgePill("Not Set", systemImage: "key", tint: .orange)
            }
        }

        LCAgentSecretInputRow(
            placeholder: hasStoredKey ? "Enter new key to replace…" : "Bedrock API Key (ABSK…)",
            text: $apiKeyInput,
            isRevealed: $revealAPIKey,
            accessibilityLabel: "Amazon Bedrock API Key",
            onSubmit: onSaveBearerKey
        )

        Button("Save Key", action: onSaveBearerKey)
            .fontWeight(.medium)
            .disabled(sanitizedAPIKey.isEmpty)

        if hasStoredKey {
            Button("Clear Key", role: .destructive, action: onRequestClearBearerKey)
        }
    }

    @ViewBuilder
    private var awsSigV4Rows: some View {
        LabeledContent("Keychain Status") {
            if hasStoredAWSCredentials {
                LCAgentBadgePill(
                    maskedAWSAccessKeyPreview ?? "AWS Keys Stored",
                    systemImage: "lock.fill",
                    tint: .green
                )
            } else {
                LCAgentBadgePill("Not Set", systemImage: "key", tint: .orange)
            }
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Access Key ID")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(
                hasStoredAWSCredentials ? "Enter new Access Key ID to replace…" : "AKIA… or ASIA…",
                text: $awsAccessKeyIDInput
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.subheadline.monospaced())
            .accessibilityLabel("AWS Access Key ID")
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Secret Access Key")
                .font(.caption)
                .foregroundStyle(.secondary)
            LCAgentSecretInputRow(
                placeholder: hasStoredAWSCredentials ? "Enter new Secret Access Key…" : "AWS Secret Access Key",
                text: $awsSecretAccessKeyInput,
                isRevealed: $revealAWSSecretKey,
                accessibilityLabel: "AWS Secret Access Key",
                onSubmit: onSaveAWSKeys
            )
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Session Token (Optional)")
                .font(.caption)
                .foregroundStyle(.secondary)
            LCAgentSecretInputRow(
                placeholder: "STS Session Token (for ASIA… credentials)",
                text: $awsSessionTokenInput,
                isRevealed: $revealAWSSessionToken,
                accessibilityLabel: "AWS Session Token",
                onSubmit: onSaveAWSKeys
            )
        }

        Button("Save AWS Keys", action: onSaveAWSKeys)
            .fontWeight(.medium)
            .disabled(!canSaveAWSKeys)

        if hasStoredAWSCredentials {
            Button("Clear AWS Keys", role: .destructive, action: onRequestClearAWSKeys)
        }
    }
}

// MARK: - Azure OpenAI Endpoint & Auth Section

struct LCAgentAzureOpenAISection: View {
    @Binding var azureEndpointURL: String
    @Binding var azureAuthMode: LCAgentAuthMode
    @Binding var azureUseResponsesAPI: Bool
    @Binding var apiKeyInput: String
    @Binding var revealAPIKey: Bool

    let hasStoredKey: Bool
    let maskedKeyPreview: String?
    let isTestingConnection: Bool
    let connectionSuccess: Bool?
    let connectionMessage: String?
    let connectionLatencyMs: Int?
    let connectionUsedFallback: Bool

    let onSaveKey: () -> Void
    let onRequestClearKey: () -> Void
    let onTestConnection: () -> Void

    private var trimmedEndpoint: String {
        azureEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var endpointValidationMessage: String? {
        LCAgentEndpointValidator.validationMessage(for: azureEndpointURL)
    }

    private var sanitizedInput: String {
        LCAgentKeychain.sanitizeSecret(apiKeyInput)
    }

    private var canTestConnection: Bool {
        !isTestingConnection
            && !trimmedEndpoint.isEmpty
            && endpointValidationMessage == nil
            && (hasStoredKey || !sanitizedInput.isEmpty)
    }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Endpoint URL")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(
                    "https://my-resource.openai.azure.com/openai/v1",
                    text: $azureEndpointURL,
                    axis: .vertical
                )
                .lineLimit(1...3)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.subheadline.monospaced())
                .accessibilityLabel("Azure OpenAI Endpoint URL")
            }

            if let endpointValidationMessage {
                Label(endpointValidationMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Picker("Authentication", selection: $azureAuthMode) {
                ForEach(LCAgentAuthMode.azureOpenAICases) { mode in
                    Text(authLabel(for: mode)).tag(mode)
                }
            }

            LabeledContent("Keychain Status") {
                if hasStoredKey {
                    LCAgentBadgePill(
                        maskedKeyPreview ?? "Key Stored",
                        systemImage: "lock.fill",
                        tint: .green
                    )
                } else {
                    LCAgentBadgePill("Not Set", systemImage: "key", tint: .orange)
                }
            }

            LCAgentSecretInputRow(
                placeholder: hasStoredKey
                    ? "Enter new credential to replace…"
                    : (azureAuthMode == .bearer ? "Paste Microsoft Entra ID Bearer token…" : "Paste Azure OpenAI api-key…"),
                text: $apiKeyInput,
                isRevealed: $revealAPIKey,
                accessibilityLabel: azureAuthMode == .bearer ? "Azure Entra ID Bearer Token" : "Azure OpenAI API Key",
                onSubmit: onSaveKey
            )

            Button("Save Key", action: onSaveKey)
                .fontWeight(.medium)
                .disabled(sanitizedInput.isEmpty)

            if hasStoredKey {
                Button("Clear Key", role: .destructive, action: onRequestClearKey)
            }

            Toggle("Use Responses API", isOn: $azureUseResponsesAPI)

            Button(action: onTestConnection) {
                HStack(spacing: 8) {
                    if isTestingConnection {
                        ProgressView()
                            .controlSize(.small)
                        Text("Testing Connection & Fetching Models…")
                    } else {
                        Label("Test Connection & Fetch Models", systemImage: "bolt.horizontal.circle.fill")
                            .fontWeight(.semibold)
                    }
                }
                .frame(minHeight: 44)
            }
            .disabled(!canTestConnection)

            if let connectionMessage, let connectionSuccess {
                LCAgentConnectionStatusBannerView(
                    isSuccess: connectionSuccess,
                    message: connectionMessage,
                    latencyMs: connectionLatencyMs,
                    usedFallback: connectionUsedFallback
                )
            }
        } header: {
            Text("Azure OpenAI")
        } footer: {
            Text("Supports /openai/v1 (recommended) and legacy /openai/deployments/{name}/chat/completions?api-version=… URLs.")
        }
    }

    private func authLabel(for mode: LCAgentAuthMode) -> String {
        switch mode {
        case .customHeader:
            return "api-key Header (Default)"
        case .bearer:
            return "Bearer Token (Entra ID)"
        case .none, .xAPIKey, .oauthPKCE, .awsSigV4:
            return mode.displayName
        }
    }
}

// MARK: - OpenAI Options Section

struct LCAgentOpenAIOptionsSection: View {
    @Binding var useResponsesAPI: Bool
    let isResponsesOnlyModel: Bool
    let selectedModelID: String
    @Binding var organization: String
    @Binding var project: String

    @State private var showOrgProject = false

    private var hasOrgOrProject: Bool {
        !organization.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var effectiveUseResponsesBinding: Binding<Bool> {
        Binding(
            get: { isResponsesOnlyModel ? true : useResponsesAPI },
            set: { newValue in
                guard !isResponsesOnlyModel else { return }
                useResponsesAPI = newValue
            }
        )
    }

    var body: some View {
        Section {
            Toggle("Use Responses API (/v1/responses)", isOn: effectiveUseResponsesBinding)
                .disabled(isResponsesOnlyModel)

            if isResponsesOnlyModel {
                Label(
                    "Locked ON for \(selectedModelID) — this model only supports the OpenAI Responses API (/v1/responses).",
                    systemImage: "lock.fill"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            DisclosureGroup(isExpanded: $showOrgProject) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("OpenAI-Organization")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("org-… (Optional)", text: $organization)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                        .accessibilityLabel("OpenAI Organization ID")
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("OpenAI-Project")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("proj_… (Optional)", text: $project)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                        .accessibilityLabel("OpenAI Project ID")
                }
            } label: {
                HStack {
                    Text("Organization & Project IDs")
                    Spacer()
                    if hasOrgOrProject {
                        LCAgentBadgePill("Configured", tint: .secondary)
                    }
                }
            }
        } header: {
            Text("OpenAI Options")
        } footer: {
            Text("Automatically used for o3-pro, gpt-5-pro, and Codex models.")
        }
    }
}

// MARK: - Anthropic Options Section

struct LCAgentAnthropicOptionsSection: View {
    @Binding var enablePromptCaching: Bool

    var body: some View {
        Section {
            Toggle("Prompt Caching", isOn: $enablePromptCaching)
        } header: {
            Text("Anthropic Options")
        } footer: {
            Text("Caches system prompt, tools, and history (up to 90% input savings).")
        }
    }
}

// MARK: - Collapsible Extra HTTP Headers Section

struct LCAgentExtraHeadersSection: View {
    let provider: LCAgentProviderKind
    @Binding var headers: [LCAgentExtraHeader]
    let onDeleteHeader: () -> Void

    private enum HeaderFieldFocus: Hashable {
        case name(UUID)
        case value(UUID)
    }

    @State private var isExpanded = false
    @FocusState private var focusedField: HeaderFieldFocus?

    private var normalizedNameCounts: [String: Int] {
        var counts: [String: Int] = [:]
        for header in headers {
            let sanitized = LCAgentKeychain.sanitizeHeaderName(header.name, fallback: "")
            guard !sanitized.isEmpty else { continue }
            counts[sanitized.lowercased(), default: 0] += 1
        }
        return counts
    }

    private var validConfiguredCount: Int {
        headers.filter { header in
            let sanitized = LCAgentKeychain.sanitizeHeaderName(header.name, fallback: "")
            let value = header.value.trimmingCharacters(in: .whitespacesAndNewlines)
            return !sanitized.isEmpty && !value.isEmpty
        }.count
    }

    private var disclosureTitle: String {
        validConfiguredCount > 0 ? "Extra HTTP Headers (\(validConfiguredCount))" : "Extra HTTP Headers"
    }

    private func warningMessage(for header: LCAgentExtraHeader, counts: [String: Int]) -> String? {
        let trimmedName = header.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }
        let sanitized = LCAgentKeychain.sanitizeHeaderName(trimmedName, fallback: "")
        if sanitized.isEmpty {
            return "Invalid or restricted HTTP header name."
        }
        if (counts[sanitized.lowercased()] ?? 0) > 1 {
            return "Duplicate header name (case-insensitive)."
        }
        return nil
    }

    private func nameBinding(for id: UUID) -> Binding<String> {
        Binding(
            get: {
                headers.first(where: { $0.id == id })?.name ?? ""
            },
            set: { newValue in
                guard let index = headers.firstIndex(where: { $0.id == id }) else { return }
                headers[index].name = newValue
            }
        )
    }

    private func valueBinding(for id: UUID) -> Binding<String> {
        Binding(
            get: {
                headers.first(where: { $0.id == id })?.value ?? ""
            },
            set: { newValue in
                guard let index = headers.firstIndex(where: { $0.id == id }) else { return }
                headers[index].value = newValue
            }
        )
    }

    var body: some View {
        let nameCounts = normalizedNameCounts

        Section {
            DisclosureGroup(isExpanded: $isExpanded) {
                ForEach(headers) { header in
                    let targetID = header.id
                    let trimmedName = header.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let warning = warningMessage(for: header, counts: nameCounts)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 6) {
                                TextField("Header Name", text: nameBinding(for: targetID))
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.caption.monospaced())
                                    .focused($focusedField, equals: .name(targetID))
                                    .accessibilityLabel("Extra HTTP Header Name")

                                Divider()

                                TextField("Header Value", text: valueBinding(for: targetID))
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.caption.monospaced())
                                    .focused($focusedField, equals: .value(targetID))
                                    .accessibilityLabel("Extra HTTP Header Value")
                            }

                            Button(role: .destructive) {
                                focusedField = nil
                                headers.removeAll { $0.id == targetID }
                                onDeleteHeader()
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(.red)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(trimmedName.isEmpty ? "Remove empty header" : "Remove header \(trimmedName)")
                        }

                        if let warning {
                            Label(warning, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                    .padding(.vertical, 2)
                }

                Button {
                    headers.append(LCAgentExtraHeader())
                } label: {
                    Label("Add Header", systemImage: "plus.circle.fill")
                        .frame(minHeight: 44)
                }

                Text("e.g. cf-aig-authorization for Cloudflare AI Gateway or custom proxy headers.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } label: {
                Label(disclosureTitle, systemImage: "list.bullet.rectangle.portrait")
            }
        }
        .onChange(of: provider) { _, _ in
            focusedField = nil
            isExpanded = false
        }
    }
}
