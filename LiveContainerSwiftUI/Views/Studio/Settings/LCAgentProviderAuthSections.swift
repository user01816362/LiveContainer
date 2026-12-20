//
//  LCAgentProviderAuthSections.swift
//  LiveContainerSwiftUI
//
//  Provider picker, custom/local endpoint with PKCE OAuth, standard cloud credentials, Apple on-device section, and shared secret/connection UI.
//

import SwiftUI

// MARK: - Provider Picker Section

struct LCAgentProviderPickerSection: View {
    @Binding var activeProvider: LCAgentProviderKind
    let wireFormatName: String

    var body: some View {
        Section {
            Picker("Provider", selection: $activeProvider) {
                ForEach(LCAgentProviderKind.allCases) { provider in
                    Label(provider.displayName, systemImage: provider.systemImage)
                        .tag(provider)
                }
            }

            LabeledContent("Protocol") {
                Text(wireFormatName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Model Provider")
        } footer: {
            Text("Credentials are stored exclusively in the iOS Keychain (AfterFirstUnlockThisDeviceOnly) and never written to plain-text settings.")
        }
    }
}

// MARK: - Custom / Local Endpoint & Optional Authentication Section

struct LCAgentCustomEndpointAndAuthSection: View {
    @Binding var customBaseURL: String
    @Binding var customWireFormat: LCAgentWireFormat
    @Binding var customAuthMode: LCAgentAuthMode
    @Binding var customAuthHeaderName: String
    @Binding var oauthConfig: LCAgentOAuthConfig
    @Binding var apiKeyInput: String
    @Binding var revealAPIKey: Bool

    let hasStoredKey: Bool
    let maskedKeyPreview: String?
    let hasStoredOAuthToken: Bool
    let isAuthenticatingOAuth: Bool
    let isTestingConnection: Bool
    let connectionSuccess: Bool?
    let connectionMessage: String?
    let connectionLatencyMs: Int?
    let connectionUsedFallback: Bool

    let onSaveKey: () -> Void
    let onRequestClearKey: () -> Void
    let onStartOAuth: () -> Void
    let onRequestSignOutOAuth: () -> Void
    let onTestConnection: () -> Void

    private static let customWireFormats: [LCAgentWireFormat] = LCAgentWireFormat.allCases.filter {
        $0 != .appleOnDevice && $0 != .awsBedrockConverse
    }

    private var endpointValidationMessage: String? {
        LCAgentEndpointValidator.validationMessage(for: customBaseURL)
    }

    private var sanitizedInput: String {
        LCAgentKeychain.sanitizeSecret(apiKeyInput)
    }

    var body: some View {
        Section {
            // 1. Base URL + inline validation
            VStack(alignment: .leading, spacing: 4) {
                Text("Base URL")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("http://127.0.0.1:11434/v1", text: $customBaseURL, axis: .vertical)
                    .lineLimit(1...3)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.subheadline.monospaced())
                    .accessibilityLabel("Custom Endpoint Base URL")
            }

            if let endpointValidationMessage {
                Label(endpointValidationMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            // 2. Wire Format
            Picker("Wire Format", selection: $customWireFormat) {
                ForEach(Self.customWireFormats) { format in
                    Text(format.displayName).tag(format)
                }
            }

            // 3. Optional Authentication directly below URL & Wire Format
            Picker("Authentication", selection: $customAuthMode) {
                ForEach(LCAgentAuthMode.customEndpointCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            switch customAuthMode {
            case .none:
                Label(
                    "No authentication header will be sent (ideal for local Ollama, LM Studio, vLLM, or open gateways).",
                    systemImage: "lock.open"
                )
                .font(.caption)
                .foregroundStyle(.secondary)

            case .customHeader:
                VStack(alignment: .leading, spacing: 4) {
                    Text("Header Name")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("X-API-Key", text: $customAuthHeaderName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                        .accessibilityLabel("Custom Authentication Header Name")
                }

                optionalTokenRows(placeholder: hasStoredKey ? "Enter new token to replace…" : "Token (Optional)")

            case .bearer, .xAPIKey:
                optionalTokenRows(placeholder: hasStoredKey ? "Enter new token to replace…" : "API Token (Optional)")

            case .oauthPKCE:
                oauthControls

            case .awsSigV4:
                Label(
                    "Use the dedicated AWS Bedrock provider preset above for AWS SigV4 signing.",
                    systemImage: "info.circle"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            // 4. Test Connection & Fetch Models right inside the Endpoint/Auth section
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
            .disabled(isTestingConnection || endpointValidationMessage != nil)

            if let connectionMessage, let connectionSuccess {
                LCAgentConnectionStatusBannerView(
                    isSuccess: connectionSuccess,
                    message: connectionMessage,
                    latencyMs: connectionLatencyMs,
                    usedFallback: connectionUsedFallback
                )
            }
        } header: {
            Text("Custom / Local Endpoint")
        } footer: {
            Text("Remote endpoints require HTTPS. Plain HTTP is allowed for localhost, 127.0.0.1, private LAN IPs, and *.local hosts (Ollama, LM Studio, vLLM, or proxy gateways).")
        }
    }

    @ViewBuilder
    private func optionalTokenRows(placeholder: String) -> some View {
        if hasStoredKey {
            LabeledContent("Saved Token") {
                LCAgentBadgePill(
                    maskedKeyPreview ?? "Stored in Keychain",
                    systemImage: "lock.fill",
                    tint: .green
                )
            }
        }

        LCAgentSecretInputRow(
            placeholder: placeholder,
            text: $apiKeyInput,
            isRevealed: $revealAPIKey,
            accessibilityLabel: "Custom Endpoint API Token",
            onSubmit: onSaveKey
        )

        Text("Leave blank if your endpoint does not require a token.")
            .font(.caption)
            .foregroundStyle(.secondary)

        if !sanitizedInput.isEmpty {
            Button("Save Token", action: onSaveKey)
                .fontWeight(.medium)
        }

        if hasStoredKey {
            Button("Clear Token", role: .destructive, action: onRequestClearKey)
        }
    }

    @ViewBuilder
    private var oauthControls: some View {
        LabeledContent("OAuth Session") {
            if hasStoredOAuthToken {
                LCAgentBadgePill("Signed In", systemImage: "checkmark.seal.fill", tint: .green)
            } else {
                LCAgentBadgePill("Not Signed In", systemImage: "person.badge.key", tint: .secondary)
            }
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Authorization URL")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("https://…/authorize", text: $oauthConfig.authorizationEndpoint, axis: .vertical)
                .lineLimit(1...3)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.subheadline.monospaced())
                .accessibilityLabel("OAuth Authorization URL")
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Token URL")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("https://…/token", text: $oauthConfig.tokenEndpoint, axis: .vertical)
                .lineLimit(1...3)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.subheadline.monospaced())
                .accessibilityLabel("OAuth Token URL")
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Client ID")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Client ID", text: $oauthConfig.clientID)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline.monospaced())
                .accessibilityLabel("OAuth Client ID")
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Redirect URI")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("livecontainer://oauth/callback", text: $oauthConfig.redirectURI, axis: .vertical)
                .lineLimit(1...2)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.subheadline.monospaced())
                .accessibilityLabel("OAuth Redirect URI")
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Scope")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("openid profile", text: $oauthConfig.scope)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline.monospaced())
                .accessibilityLabel("OAuth Scope")
        }

        Button(action: onStartOAuth) {
            HStack(spacing: 8) {
                if isAuthenticatingOAuth {
                    ProgressView()
                        .controlSize(.small)
                    Text("Authenticating…")
                } else {
                    Label("Sign In with OAuth (PKCE)", systemImage: "person.badge.key.fill")
                }
            }
            .frame(minHeight: 44)
        }
        .disabled(
            isAuthenticatingOAuth
            || oauthConfig.authorizationEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || oauthConfig.tokenEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || oauthConfig.clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )

        if hasStoredOAuthToken {
            Button("Sign Out of OAuth", role: .destructive, action: onRequestSignOutOAuth)
        }
    }
}

// MARK: - Standard Cloud Provider Authentication Section

struct LCAgentStandardCredentialsSection: View {
    let provider: LCAgentProviderKind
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

    private var sanitizedInput: String {
        LCAgentKeychain.sanitizeSecret(apiKeyInput)
    }

    private var headerHint: String {
        switch provider {
        case .anthropic:
            return "Sent via official x-api-key header."
        case .gemini:
            return "Sent via official x-goog-api-key header."
        case .openAI, .deepSeek, .openRouter, .xAI, .groq, .mistral:
            return "Sent via official Authorization: Bearer header."
        case .awsBedrock, .azureOpenAI, .custom, .appleFoundationModels:
            return ""
        }
    }

    var body: some View {
        Section {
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
                placeholder: hasStoredKey ? "Enter new key to replace…" : "Paste \(provider.displayName) API key…",
                text: $apiKeyInput,
                isRevealed: $revealAPIKey,
                accessibilityLabel: "\(provider.displayName) API Key",
                onSubmit: onSaveKey
            )

            Button("Save Key", action: onSaveKey)
                .fontWeight(.medium)
                .disabled(sanitizedInput.isEmpty)

            if hasStoredKey {
                Button("Clear Key", role: .destructive, action: onRequestClearKey)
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
            .disabled(isTestingConnection || (!hasStoredKey && sanitizedInput.isEmpty))

            if let connectionMessage, let connectionSuccess {
                LCAgentConnectionStatusBannerView(
                    isSuccess: connectionSuccess,
                    message: connectionMessage,
                    latencyMs: connectionLatencyMs,
                    usedFallback: connectionUsedFallback
                )
            }
        } header: {
            Text("Authentication")
        } footer: {
            if !headerHint.isEmpty {
                Text(headerHint)
            }
        }
    }
}

// MARK: - Shared Secret Input Row & Connection Banner

struct LCAgentSecretInputRow: View {
    let placeholder: String
    @Binding var text: String
    @Binding var isRevealed: Bool
    let accessibilityLabel: String
    let onSubmit: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if isRevealed {
                    TextField(placeholder, text: $text)
                } else {
                    SecureField(placeholder, text: $text)
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.subheadline.monospaced())
            .submitLabel(.done)
            .onSubmit(onSubmit)
            .accessibilityLabel(accessibilityLabel)

            Button {
                isRevealed.toggle()
            } label: {
                Image(systemName: isRevealed ? "eye.slash" : "eye")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isRevealed ? "Hide credential" : "Show credential")
        }
    }
}

struct LCAgentConnectionStatusBannerView: View {
    let isSuccess: Bool
    let message: String
    let latencyMs: Int?
    let usedFallback: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isSuccess ? Color.green : Color.red)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(message)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(isSuccess ? Color.primary : Color.red)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        if let latencyMs {
                            LCAgentBadgePill("\(latencyMs) ms", systemImage: "speedometer", tint: isSuccess ? .green : .secondary)
                        }
                        if usedFallback && isSuccess {
                            LCAgentBadgePill("Probe Fallback", tint: .orange)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 4)
        .textSelection(.enabled)
    }
}

// MARK: - Apple On-Device Section

struct LCAgentAppleOnDeviceSection: View {
    let isTestingConnection: Bool
    let connectionSuccess: Bool?
    let connectionMessage: String?
    let connectionLatencyMs: Int?
    let onTestConnection: () -> Void

    var body: some View {
        Section {
            Label("Runs locally using Apple Foundation Models with no API key required.", systemImage: "apple.intelligence")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Label(
                "Tool-calling (file edits, builds, terminal, and MCP tools) requires a cloud provider. Apple Foundation Models runs in chat-only mode.",
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(.caption)
            .foregroundStyle(.orange)

            Button(action: onTestConnection) {
                HStack(spacing: 8) {
                    if isTestingConnection {
                        ProgressView()
                            .controlSize(.small)
                        Text("Checking Availability…")
                    } else {
                        Label("Check On-Device Availability", systemImage: "checkmark.shield")
                    }
                }
                .frame(minHeight: 44)
            }
            .disabled(isTestingConnection)

            if let connectionMessage, let connectionSuccess {
                LCAgentConnectionStatusBannerView(
                    isSuccess: connectionSuccess,
                    message: connectionMessage,
                    latencyMs: connectionLatencyMs,
                    usedFallback: false
                )
            }
        } header: {
            Text("Apple Intelligence")
        }
    }
}
