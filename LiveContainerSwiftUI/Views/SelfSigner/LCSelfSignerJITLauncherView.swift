//
//  LCSelfSignerJITLauncherView.swift
//  LiveContainerSwiftUI
//
//  Standalone Liquid Glass External App JIT Launcher powered by
//  LCBuiltInJITService (TXM / loopback debugger attach) and LCSelfSignerManager.
//

import SwiftUI
import UIKit

struct LCSelfSignerJITLauncherView: View {
    private let jitService = LCBuiltInJITService.shared
    private let selfSigner = LCSelfSignerManager.shared

    @State private var searchText: String = ""
    @State private var showSystemApps: Bool = false
    @State private var isLogsExpanded: Bool = false
    @State private var isManualLaunchSheetPresented: Bool = false
    @State private var manualBundleID: String = ""
    @State private var manualDisplayName: String = ""
    @State private var didCopyLogs: Bool = false
    @State private var toastMessage: String?

    private var filteredApps: [LCBuiltInJITService.ExternalInstalledApp] {
        let base = showSystemApps
            ? jitService.installedExternalApps
            : jitService.installedExternalApps.filter { !$0.isSystemApp }

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return base }
        return base.filter { app in
            app.displayName.localizedCaseInsensitiveContains(query)
                || app.bundleID.localizedCaseInsensitiveContains(query)
        }
    }

    private var canLaunchJIT: Bool {
        selfSigner.canRunDeviceTunnelOperation && !jitService.isBusy && !selfSigner.isBusy
    }

    var body: some View {
        List {
            if !selfSigner.canRunDeviceTunnelOperation {
                prerequisiteGuardSection
            }

            sessionStatusSection

            if let error = jitService.lastError, !error.isEmpty {
                errorBannerSection(error)
            }

            installedAppsSection
            diagnosticLogsSection
        }
        .listStyle(.insetGrouped)
        .tint(.blue)
        .scrollBounceBehavior(.basedOnSize)
        .navigationTitle("Standalone JIT Launcher")
        .toolbarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search apps or bundle IDs")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    isManualLaunchSheetPresented = true
                } label: {
                    Image(systemName: "terminal")
                }
                .disabled(!selfSigner.canRunDeviceTunnelOperation)
                .accessibilityLabel("Launch by Bundle ID")

                Button {
                    Task { await refreshAll() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(jitService.isLoadingApps || !selfSigner.canRunDeviceTunnelOperation)
                .accessibilityLabel("Refresh installed apps")
            }
        }
        .refreshable {
            await refreshAll()
        }
        .task {
            await selfSigner.refreshDiagnostics()
            if selfSigner.canRunDeviceTunnelOperation && jitService.installedExternalApps.isEmpty {
                await jitService.refreshInstalledExternalApps()
            }
        }
        .sheet(isPresented: $isManualLaunchSheetPresented) {
            manualBundleIDSheet
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .lcToast(message: $toastMessage)
    }

    // MARK: - Prerequisite Guard Banner

    private var prerequisiteGuardSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title3)
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Device Tunnel Required")
                            .font(.subheadline.weight(.semibold))
                        Text(
                            selfSigner.deviceTunnelBlockingReason
                                ?? "Pair this device and connect the Loopback VPN on Wi-Fi to launch apps with JIT."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }

                NavigationLink {
                    LCSelfSignerPairingVPNView()
                } label: {
                    Label("Open Pairing & Loopback", systemImage: "network.badge.shield.half.filled")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .tint(.orange)
                .controlSize(.regular)
            }
            .padding(14)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)
        }
    }

    // MARK: - Active Session Status Card

    private var sessionStatusSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: sessionIconName)
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(sessionTint)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(sessionHeadline)
                            .font(.headline)
                            .lineLimit(1)
                        Text(sessionSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    Spacer(minLength: 4)

                    LCStatusPill(
                        text: sessionPillText,
                        tint: sessionTint,
                        font: .caption.weight(.semibold),
                        horizontalPadding: 9,
                        verticalPadding: 4
                    )
                }

                switch jitService.state {
                case .idle:
                    EmptyView()

                case .connecting(let detail), .attaching(let detail):
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                case .active(let pid, let bundleID, _, let mode):
                    VStack(alignment: .leading, spacing: 6) {
                        LabeledContent("PID") {
                            Text("\(pid)")
                                .font(.caption.monospacedDigit().weight(.semibold))
                        }
                        LabeledContent("Bundle ID") {
                            Text(bundleID)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                        LabeledContent("JIT Mode") {
                            LCStatusPill(text: mode, tint: .green, horizontalPadding: 8, verticalPadding: 2)
                        }
                    }
                    .font(.caption)
                    .padding(10)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    GlassEffectContainer {
                        Button(role: .destructive) {
                            Task {
                                await jitService.detach()
                                toastMessage = "Detached JIT debugger."
                            }
                        } label: {
                            Label("Detach Debugger", systemImage: "eject.circle.fill")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                        .tint(.red)
                        .controlSize(.large)
                        .disabled(jitService.isBusy)
                    }

                case .failed(let reason):
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .padding(14)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)
        }
    }

    private func errorBannerSection(_ message: String) -> some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
                Spacer(minLength: 4)
            }
        }
    }

    // MARK: - Installed Apps Section

    private var installedAppsSection: some View {
        Section {
            Toggle("Show System Apps", isOn: $showSystemApps)

            if jitService.isLoadingApps {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading installed apps over device tunnel…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else if filteredApps.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(
                        searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? "No Installed Apps Loaded"
                            : "No Matching Apps"
                    )
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                    Text(
                        selfSigner.canRunDeviceTunnelOperation
                            ? "Pull down to refresh the device app list, or launch any app by Bundle ID."
                            : "Connect Loopback VPN and pair this device first to query installed apps."
                    )
                    .font(.caption)
                    .foregroundStyle(.tertiary)

                    if selfSigner.canRunDeviceTunnelOperation {
                        Button {
                            Task { await jitService.refreshInstalledExternalApps() }
                        } label: {
                            Label("Load Installed Apps", systemImage: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .padding(.top, 2)
                    }
                }
                .padding(.vertical, 4)
            } else {
                ForEach(filteredApps) { app in
                    ExternalAppJITRow(
                        app: app,
                        isLaunchDisabled: !canLaunchJIT,
                        isActiveApp: isAppCurrentlyActive(app),
                        onLaunch: {
                            Task {
                                await jitService.launchExternalAppWithJIT(app)
                            }
                        }
                    )
                }
            }

            Button {
                isManualLaunchSheetPresented = true
            } label: {
                Label("Launch Custom Bundle ID…", systemImage: "terminal.fill")
                    .font(.subheadline.weight(.medium))
            }
            .disabled(!selfSigner.canRunDeviceTunnelOperation)
        } header: {
            Text("Installed Device Apps (\(filteredApps.count))")
        } footer: {
            Text("Launches any installed iOS app directly with on-device TXM / loopback JIT attached — no external JIT app or computer required.")
        }
    }

    // MARK: - Diagnostic Logs Section

    private var diagnosticLogsSection: some View {
        Section {
            DisclosureGroup(isExpanded: $isLogsExpanded) {
                if jitService.logs.isEmpty {
                    Text("No diagnostic log entries yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Button {
                                copyLogs()
                            } label: {
                                Label(didCopyLogs ? "Copied" : "Copy", systemImage: didCopyLogs ? "checkmark" : "doc.on.doc")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)

                            Button(role: .destructive) {
                                jitService.clearLogs()
                                toastMessage = "Cleared JIT logs."
                            } label: {
                                Label("Clear", systemImage: "trash")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.glass)
                            .tint(.red)
                            .controlSize(.small)

                            Spacer()
                        }

                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(jitService.logs.enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                        .frame(maxHeight: 220)
                    }
                    .padding(.vertical, 4)
                }
            } label: {
                HStack(spacing: 8) {
                    Label("Diagnostic Logs", systemImage: "doc.text.magnifyingglass")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    if !jitService.logs.isEmpty {
                        LCStatusPill(
                            text: "\(jitService.logs.count)",
                            tint: .secondary,
                            font: .caption2.monospacedDigit().weight(.semibold)
                        )
                    }
                }
            }
        }
    }

    // MARK: - Manual Bundle ID Launch Sheet

    private var manualBundleIDSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("com.example.app", text: $manualBundleID)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)

                    TextField("Display Name (optional)", text: $manualDisplayName)
                        .textInputAutocapitalization(.words)
                } header: {
                    Text("Target Application")
                } footer: {
                    Text("Enter the exact CFBundleIdentifier of an app installed on this device.")
                }

                Section {
                    Button {
                        let bundleID = manualBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
                        let display = manualDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
                        isManualLaunchSheetPresented = false
                        Task {
                            await jitService.launchExternalAppWithJIT(
                                bundleID: bundleID,
                                displayName: display.isEmpty ? nil : display
                            )
                        }
                    } label: {
                        Label("Launch with JIT", systemImage: "bolt.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.blue)
                    .controlSize(.large)
                    .disabled(
                        manualBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || !canLaunchJIT
                    )
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            }
            .navigationTitle("Launch by Bundle ID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        isManualLaunchSheetPresented = false
                    }
                }
            }
        }
    }

    // MARK: - Session Display Helpers

    private var sessionIconName: String {
        switch jitService.state {
        case .idle: "bolt.shield"
        case .connecting, .attaching: "bolt.horizontal.circle.fill"
        case .active: "bolt.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    private var sessionTint: Color {
        switch jitService.state {
        case .idle: .secondary
        case .connecting, .attaching: .blue
        case .active: .green
        case .failed: .red
        }
    }

    private var sessionHeadline: String {
        switch jitService.state {
        case .idle: "Ready to Attach JIT"
        case .connecting: "Connecting Tunnel…"
        case .attaching: "Attaching Debugger…"
        case .active(_, _, let appName, _): appName
        case .failed: "JIT Attach Failed"
        }
    }

    private var sessionSubtitle: String {
        switch jitService.state {
        case .idle: "Select an app below to launch with built-in standalone JIT."
        case .connecting(let msg), .attaching(let msg): msg
        case .active(let pid, _, _, let mode): "Attached (PID \(pid)) • \(mode)"
        case .failed: "Check Pairing & Loopback status or inspect diagnostic logs."
        }
    }

    private var sessionPillText: String {
        switch jitService.state {
        case .idle: "Idle"
        case .connecting: "Connecting"
        case .attaching: "Attaching"
        case .active: "Active"
        case .failed: "Failed"
        }
    }

    private func isAppCurrentlyActive(_ app: LCBuiltInJITService.ExternalInstalledApp) -> Bool {
        if case .active(_, let bundleID, _, _) = jitService.state {
            return bundleID == app.bundleID
        }
        return false
    }

    private func refreshAll() async {
        await selfSigner.refreshDiagnostics()
        guard selfSigner.canRunDeviceTunnelOperation else { return }
        await jitService.refreshInstalledExternalApps()
    }

    private func copyLogs() {
        UIPasteboard.general.string = jitService.logs.joined(separator: "\n")
        didCopyLogs = true
        toastMessage = "Copied JIT logs."
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            didCopyLogs = false
        }
    }
}

private struct ExternalAppJITRow: View {
    let app: LCBuiltInJITService.ExternalInstalledApp
    let isLaunchDisabled: Bool
    let isActiveApp: Bool
    let onLaunch: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(app.displayName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if app.isSystemApp {
                        LCStatusPill(text: "System", tint: .secondary, horizontalPadding: 6, verticalPadding: 1.5)
                    }
                    if isActiveApp {
                        LCStatusPill(text: "JIT Active", tint: .green, horizontalPadding: 6, verticalPadding: 1.5)
                    }
                }
                Text(app.version.isEmpty ? app.bundleID : "v\(app.version) • \(app.bundleID)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            Button(action: onLaunch) {
                Label("Launch with JIT", systemImage: "bolt.fill")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .buttonStyle(.glassProminent)
            .tint(.blue)
            .controlSize(.small)
            .disabled(isLaunchDisabled)
        }
        .padding(.vertical, 3)
    }
}
