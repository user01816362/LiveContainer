//
//  LCAgentMCPSettingsViews.swift
//  LiveContainerSwiftUI
//
//  MCP servers list section, row view, server editor sheet, and tool inspector sheet.
//

import SwiftUI

// MARK: - MCP Servers Section

struct LCAgentMCPServersSection: View {
    private let mcpManager = LCMCPClientManager.shared

    @State private var showAddSheet = false
    @State private var editingServer: LCMCPServerConfig? = nil
    @State private var inspectingServer: LCMCPServerConfig? = nil
    @State private var serverPendingDelete: LCMCPServerConfig? = nil

    private var hasEnabledServers: Bool {
        mcpManager.servers.contains(where: \.isEnabled)
    }

    var body: some View {
        Section {
            if mcpManager.servers.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "server.rack")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("No MCP Servers Configured")
                            .font(.subheadline.weight(.medium))
                        Text("Connect Streamable HTTP (MCP 2025-06-18) servers to give the agent external tools and resources.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            } else {
                ForEach(mcpManager.servers) { server in
                    LCAgentMCPServerRow(
                        server: server,
                        state: mcpManager.connectionStates[server.id] ?? .disconnected,
                        onToggleEnabled: { isEnabled in
                            mcpManager.setServerEnabled(id: server.id, isEnabled: isEnabled)
                            if isEnabled {
                                Task { await mcpManager.connectAndDiscover(serverId: server.id) }
                            }
                        },
                        onConnect: {
                            Task { await mcpManager.connectAndDiscover(serverId: server.id) }
                        },
                        onInspect: {
                            inspectingServer = server
                        },
                        onEdit: {
                            editingServer = server
                        },
                        onDelete: {
                            serverPendingDelete = server
                        }
                    )
                }
            }

            Button {
                showAddSheet = true
            } label: {
                Label("Add MCP Server", systemImage: "plus.circle.fill")
            }

            if hasEnabledServers {
                Button {
                    Task { await mcpManager.connectAllEnabled() }
                } label: {
                    Label("Connect & Discover All Enabled", systemImage: "bolt.horizontal.circle")
                }
            }
        } header: {
            Text("MCP Servers (Model Context Protocol)")
        } footer: {
            Text("Connected MCP tools are automatically exposed to the agent as mcp__<server>__<tool> (plus mcp_list_resources / mcp_read_resource). Auth tokens are stored in iOS Keychain and scrubbed from tool outputs.")
        }
        .sheet(isPresented: $showAddSheet) {
            LCAgentMCPServerEditorSheet(existingServer: nil)
        }
        .sheet(item: $editingServer) { server in
            LCAgentMCPServerEditorSheet(existingServer: server)
        }
        .sheet(item: $inspectingServer) { server in
            LCAgentMCPInspectorSheet(server: server)
        }
        .confirmationDialog(
            "Delete MCP Server?",
            isPresented: Binding(
                get: { serverPendingDelete != nil },
                set: { if !$0 { serverPendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = serverPendingDelete {
                Button("Delete \"\(target.name)\"", role: .destructive) {
                    mcpManager.deleteServer(id: target.id)
                    serverPendingDelete = nil
                }
            }
            Button("Cancel", role: .cancel) {
                serverPendingDelete = nil
            }
        } message: {
            Text("This removes the MCP server configuration and deletes its stored authentication token from the iOS Keychain.")
        }
    }
}

private struct LCAgentMCPServerRow: View {
    let server: LCMCPServerConfig
    let state: LCMCPConnectionState
    let onToggleEnabled: (Bool) -> Void
    let onConnect: () -> Void
    let onInspect: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    private var statusColor: Color {
        switch state {
        case .connected:
            return .green
        case .connecting:
            return .orange
        case .error:
            return .red
        case .disconnected:
            return .secondary
        }
    }

    private var hostPreview: String {
        if let parsed = URL(string: server.url), let host = parsed.host, !host.isEmpty {
            let portPart = parsed.port.map { ":\($0)" } ?? ""
            return "\(host)\(portPart)\(parsed.path)"
        }
        return server.url
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                if state.isConnecting {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 9, height: 9)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(server.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(server.transport.shortLabel)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.secondary.opacity(0.14), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                    Text(hostPreview)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Toggle("", isOn: Binding(
                    get: { server.isEnabled },
                    set: { onToggleEnabled($0) }
                ))
                .labelsHidden()
                .accessibilityLabel("Enable \(server.name)")
            }

            HStack(spacing: 12) {
                Text(state.statusSummary)
                    .font(.caption)
                    .foregroundStyle(state.errorMessage != nil ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .lineLimit(2)

                Spacer(minLength: 4)

                if server.isEnabled {
                    Button(state.isConnected ? "Refresh" : "Connect") {
                        onConnect()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderless)
                    .disabled(state.isConnecting)
                }

                if state.isConnected {
                    Button("Inspect") {
                        onInspect()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderless)
                }

                Menu {
                    Button {
                        onConnect()
                    } label: {
                        Label("Connect & Discover", systemImage: "bolt.horizontal")
                    }
                    .disabled(!server.isEnabled || state.isConnecting)

                    Button {
                        onInspect()
                    } label: {
                        Label("Inspect Tools & Resources", systemImage: "wrench.and.screwdriver")
                    }

                    Button {
                        onEdit()
                    } label: {
                        Label("Edit Server", systemImage: "pencil")
                    }

                    Divider()

                    Button(role: .destructive) {
                        onDelete()
                    } label: {
                        Label("Delete Server", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("More actions for \(server.name)")
            }
        }
        .padding(.vertical, 3)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("Delete", systemImage: "trash")
            }
            Button {
                onEdit()
            } label: {
                Label("Edit", systemImage: "pencil")
            }
            .tint(.blue)
        }
    }
}

private struct LCAgentMCPServerEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let mcpManager = LCMCPClientManager.shared

    let existingServer: LCMCPServerConfig?

    @State private var serverId: String
    @State private var name: String
    @State private var url: String
    @State private var transport: LCMCPTransportKind
    @State private var authMode: LCMCPAuthMode
    @State private var customHeaderName: String
    @State private var isEnabled: Bool
    @State private var tokenInput: String = ""
    @State private var revealToken: Bool = false
    @State private var hasStoredToken: Bool
    @State private var maskedTokenPreview: String?
    @State private var isTesting: Bool = false
    @State private var testStatusIsSuccess: Bool? = nil
    @State private var testStatusMessage: String? = nil
    @State private var saveErrorMessage: String? = nil

    init(existingServer: LCMCPServerConfig?) {
        self.existingServer = existingServer
        let id = existingServer?.id ?? UUID().uuidString
        _serverId = State(initialValue: id)
        _name = State(initialValue: existingServer?.name ?? "")
        _url = State(initialValue: existingServer?.url ?? "")
        _transport = State(initialValue: existingServer?.transport ?? .streamableHTTP)
        _authMode = State(initialValue: existingServer?.authMode ?? .none)
        _customHeaderName = State(initialValue: existingServer?.customHeaderName ?? "X-API-Key")
        _isEnabled = State(initialValue: existingServer?.isEnabled ?? true)
        _hasStoredToken = State(initialValue: existingServer != nil ? LCAgentKeychain.hasMCPToken(for: id) : false)
        _maskedTokenPreview = State(initialValue: existingServer != nil ? LCAgentKeychain.maskedMCPTokenPreview(for: id) : nil)
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func buildDraftConfig() -> LCMCPServerConfig {
        LCMCPServerConfig(
            id: serverId,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            slug: existingServer?.slug,
            url: url.trimmingCharacters(in: .whitespacesAndNewlines),
            transport: transport,
            authMode: authMode,
            customHeaderName: LCAgentKeychain.sanitizeHeaderName(customHeaderName, fallback: "X-API-Key"),
            isEnabled: isEnabled,
            createdAt: existingServer?.createdAt ?? Date()
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Server Details") {
                    TextField("Server Name (e.g. GitHub, Context7, Local Tools)", text: $name)
                        .textInputAutocapitalization(.words)
                    TextField("https://mcp.example.com/mcp", text: $url)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())

                    Toggle("Enabled", isOn: $isEnabled)
                }

                Section {
                    Picker("Authentication", selection: $authMode) {
                        ForEach(LCMCPAuthMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }

                    if authMode == .customHeader {
                        TextField("Header Name (e.g. X-API-Key)", text: $customHeaderName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.subheadline.monospaced())
                    }

                    if authMode.requiresToken {
                        HStack(spacing: 8) {
                            if revealToken {
                                TextField("Paste auth token", text: $tokenInput)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.subheadline.monospaced())
                            } else {
                                SecureField(hasStoredToken ? "Enter new token to replace saved" : "Paste auth token", text: $tokenInput)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.subheadline.monospaced())
                            }

                            Button {
                                revealToken.toggle()
                            } label: {
                                Image(systemName: revealToken ? "eye.slash" : "eye")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(revealToken ? "Hide token" : "Show token")
                        }

                        if hasStoredToken {
                            HStack {
                                Label(
                                    maskedTokenPreview.map { "Keychain: \($0)" } ?? "Token saved in Keychain",
                                    systemImage: "key.fill"
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                Spacer()
                                Button("Clear Token", role: .destructive) {
                                    LCAgentKeychain.deleteMCPToken(for: serverId)
                                    tokenInput = ""
                                    hasStoredToken = false
                                    maskedTokenPreview = nil
                                }
                                .font(.caption)
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                } header: {
                    Text("Authentication (Keychain)")
                } footer: {
                    Text("Supports HTTPS endpoints and LAN / localhost / Tailscale HTTP servers. Tokens are stored securely in the iOS Keychain.")
                }

                Section("Discovery Test") {
                    Button {
                        runTestDiscovery()
                    } label: {
                        HStack {
                            if isTesting {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Testing & Discovering…")
                            } else {
                                Label("Test & Discover Tools", systemImage: "antenna.radiowaves.left.and.right")
                            }
                        }
                    }
                    .disabled(isTesting || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if let statusMessage = testStatusMessage, let isSuccess = testStatusIsSuccess {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(isSuccess ? .green : .red)
                                .padding(.top, 1)
                            Text(statusMessage)
                                .font(.caption)
                                .foregroundStyle(isSuccess ? AnyShapeStyle(.primary) : AnyShapeStyle(.red))
                        }
                    }
                }
            }
            .navigationTitle(existingServer == nil ? "Add MCP Server" : "Edit MCP Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saveServer()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
            .alert("MCP Server", isPresented: Binding(
                get: { saveErrorMessage != nil },
                set: { if !$0 { saveErrorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(saveErrorMessage ?? "")
            }
        }
    }

    private func runTestDiscovery() {
        let draft = buildDraftConfig()
        let liveToken = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        isTesting = true
        testStatusMessage = nil
        testStatusIsSuccess = nil

        Task {
            let result = await mcpManager.testConnection(
                config: draft,
                tokenOverride: liveToken.isEmpty ? nil : liveToken
            )
            isTesting = false
            switch result {
            case .success(let discovery):
                let serverTitle = discovery.serverInfoName.map { " (\($0))" } ?? ""
                testStatusIsSuccess = true
                testStatusMessage = "Connected\(serverTitle): discovered \(discovery.tools.count) tool\(discovery.tools.count == 1 ? "" : "s") and \(discovery.resources.count) resource\(discovery.resources.count == 1 ? "" : "s")."
            case .failure(let error):
                testStatusIsSuccess = false
                testStatusMessage = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
            }
        }
    }

    private func saveServer() {
        let draft = buildDraftConfig()
        do {
            _ = try LCAgentWebTools.validateSafeExternalURL(draft.url)
        } catch {
            saveErrorMessage = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
            return
        }

        let trimmedToken = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if draft.authMode.requiresToken {
            if !trimmedToken.isEmpty {
                do {
                    try LCAgentKeychain.saveMCPToken(trimmedToken, for: draft.id)
                } catch {
                    saveErrorMessage = error.localizedDescription
                    return
                }
            }
        } else {
            LCAgentKeychain.deleteMCPToken(for: draft.id)
        }

        if existingServer == nil {
            mcpManager.addServer(draft)
        } else {
            mcpManager.updateServer(draft)
        }

        if draft.isEnabled {
            let targetId = draft.id
            Task { await mcpManager.connectAndDiscover(serverId: targetId) }
        }
        dismiss()
    }
}

private struct LCAgentMCPInspectorSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let mcpManager = LCMCPClientManager.shared

    let server: LCMCPServerConfig

    private var state: LCMCPConnectionState {
        mcpManager.connectionStates[server.id] ?? .disconnected
    }

    private var tools: [LCMCPToolSpec] {
        mcpManager.discoveredToolsByServer[server.id] ?? []
    }

    private var resources: [LCMCPResourceSpec] {
        mcpManager.discoveredResourcesByServer[server.id] ?? []
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Connection") {
                    LabeledContent("URL") {
                        Text(server.url)
                            .font(.caption.monospaced())
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Transport", value: server.transport.displayName)
                    LabeledContent("Status", value: state.statusSummary)
                }

                Section("Tools (\(tools.count))") {
                    if tools.isEmpty {
                        Text(state.isConnected ? "This MCP server exposed 0 tools." : "Connect to discover tools.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(tools) { tool in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(tool.exposedName)
                                    .font(.subheadline.monospaced().weight(.semibold))
                                if tool.originalName != tool.exposedName {
                                    Text("Original: \(tool.originalName)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                if !tool.description.isEmpty {
                                    Text(tool.description)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Section("Resources (\(resources.count))") {
                    if resources.isEmpty {
                        Text("No resources advertised by this server.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(resources) { resource in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(resource.name)
                                    .font(.subheadline.weight(.semibold))
                                Text(resource.uri)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                if let mime = resource.mimeType, !mime.isEmpty {
                                    Text(mime)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                if !resource.description.isEmpty {
                                    Text(resource.description)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle(server.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await mcpManager.connectAndDiscover(serverId: server.id) }
                    } label: {
                        if state.isConnecting {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(state.isConnecting || !server.isEnabled)
                    .accessibilityLabel("Reconnect and Refresh")
                }
            }
        }
    }
}
