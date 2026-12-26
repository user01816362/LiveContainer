//
//  LCSelfSignerHubView.swift
//  LiveContainerSwiftUI
//

import SwiftUI
import UniformTypeIdentifiers

/// Main Liquid Glass Account & Self-Signer Hub sheet.
struct LCSelfSignerHubView: View {
    var queuedStoreIPAURL: URL? = nil
    var isInstallingQueuedStoreIPA = false
    var resumeQueuedStoreIPA: (() -> Void)? = nil
    var cancelQueuedStoreIPA: (() -> Void)? = nil

    @Bindable private var signerManager = LCSelfSignerManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var navigationPath: [LCSelfSignerManager.HubSection] = []
    @State private var isChoosingIPA = false
    @State private var appToUninstall: LCSideloadedAppRecord?
    @State private var refreshingAppID: String?
    @State private var pendingSelfUpgradeIPAURL: URL?
    @State private var isSelfReplaceInProgress = false

    var body: some View {
        NavigationStack(path: $navigationPath) {
            List {
                if let error = signerManager.lastError, !error.isEmpty {
                    Section {
                        dismissibleBanner(icon: "exclamationmark.triangle.fill", color: .red, message: error) {
                            signerManager.lastError = nil
                        }
                    }
                }

                if let queuedStoreIPAURL,
                   let resumeQueuedStoreIPA,
                   let cancelQueuedStoreIPA {
                    LCQueuedStoreInstallSection(
                        ipaURL: queuedStoreIPAURL,
                        hasAccount: signerManager.activeAccount != nil,
                        canResume: signerManager.canRunDeviceTunnelOperation,
                        isInstalling: isInstallingQueuedStoreIPA,
                        onResume: resumeQueuedStoreIPA,
                        onCancel: cancelQueuedStoreIPA
                    )
                }

                healthHeaderSection
                sideloadedAppsSection
                managementLinksSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Account & Self-Signer")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: LCSelfSignerManager.HubSection.self) { destinationView(for: $0) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await signerManager.refreshDiagnostics() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(signerManager.isBusy)
                    .accessibilityLabel("Refresh diagnostics")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .lcResultToast(payload: $signerManager.activeResultBanner)
        .tint(.blue)
        .sheet(isPresented: $signerManager.isSignInSheetPresented) {
            LCSelfSignerSignInSheet()
        }
        .fileImporter(isPresented: $isChoosingIPA, allowedContentTypes: [.ipa, .tipa], allowsMultipleSelection: false) {
            handleIPAImport($0)
        }
        .alert("Upgrade LiveContainer?", isPresented: Binding(
            get: { pendingSelfUpgradeIPAURL != nil },
            set: { if !$0 { pendingSelfUpgradeIPAURL = nil } }
        )) {
            Button("Upgrade") {
                if let url = pendingSelfUpgradeIPAURL {
                    pendingSelfUpgradeIPAURL = nil
                    Task { await performSideload(from: url, isSelfUpgrade: true) }
                }
            }
            Button("Cancel", role: .cancel) {
                pendingSelfUpgradeIPAURL = nil
            }
        } message: {
            Text("LiveContainer will minimize to the Home Screen while iOS finishes replacing the app. Reopen LiveContainer once the icon finishes updating.")
        }
        .confirmationDialog("Uninstall Sideloaded App?", item: $appToUninstall, titleVisibility: .visible) { app in
            Button("Uninstall \(app.displayName)", role: .destructive) {
                Task { await uninstall(app) }
            }
        } message: { app in
            Text("This removes \(app.displayName) (\(app.signedBundleID)) from your device.")
        }
        .task {
            let requested = signerManager.activeHubSection
            if requested != .overview, navigationPath.isEmpty {
                navigationPath = [requested]
            }
            await signerManager.refreshDiagnostics()
        }
        .onChange(of: signerManager.activeHubSection) { _, newSection in
            if newSection == .overview {
                if !navigationPath.isEmpty {
                    navigationPath.removeAll()
                }
                return
            }
            guard navigationPath.last != newSection else { return }
            navigationPath = [newSection]
        }
    }

    // MARK: - Health Header Card

    private var healthHeaderSection: some View {
        let certSummary = signerManager.hostCertificateSummary
        let pairing = signerManager.pairingStatus
        return Section {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Image(systemName: healthIcon(for: signerManager.health))
                        .font(.system(size: 32))
                        .foregroundStyle(healthColor(for: signerManager.health))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(healthTitle(for: signerManager.health)).font(.headline)
                        Text(signerManager.activeAccount?.appleID ?? "Sign in with an Apple Account to begin")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if signerManager.activeAccount == nil {
                        Button {
                            signerManager.isSignInSheetPresented = true
                        } label: {
                            Text("Sign In")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.white)
                        }
                        .buttonStyle(.glassProminent)
                        .tint(.blue)
                        .controlSize(.small)
                    }
                }

                HStack(spacing: 8) {
                    LCStatusPill(
                        text: certSummary.present ? "Cert Synced" : "Cert Missing",
                        systemImage: certSummary.present ? "checkmark.seal.fill" : "exclamationmark.shield",
                        tint: certSummary.present ? .green : .orange,
                        horizontalPadding: 8,
                        verticalPadding: 4
                    )
                    LCStatusPill(
                        text: pairing.loopbackActive ? "Loopback Active" : (pairing.isPaired ? "Paired" : "Not Paired"),
                        systemImage: pairing.isPaired ? "link.circle.fill" : "link.badge.plus",
                        tint: pairing.loopbackActive ? .green : (pairing.isPaired ? .blue : .orange),
                        horizontalPadding: 8,
                        verticalPadding: 4
                    )
                }

                if signerManager.isBusy {
                    VStack(alignment: .leading, spacing: 6) {
                        if signerManager.busyProgress > 0 {
                            ProgressView(value: min(max(signerManager.busyProgress, 0), 1))
                        } else {
                            ProgressView()
                        }
                        Text(signerManager.busyMessage.isEmpty ? "Working…" : signerManager.busyMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        if isSelfReplaceInProgress || signerManager.busyMessage.localizedCaseInsensitiveContains("LiveContainer") {
                            Text("LiveContainer will minimize to Home Screen while iOS finishes replacing the app…")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                    .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if !signerManager.canRunDeviceTunnelOperation && !signerManager.isBusy {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 6) {
                            Text(
                                signerManager.deviceTunnelBlockingReason
                                    ?? "Pair this device and connect Loopback VPN on Wi-Fi to run device operations."
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)

                            if !signerManager.isPairingInProgress {
                                Button {
                                    navigationPath = [.pairing]
                                } label: {
                                    LCGlassButtonLabel(
                                        title: "Pairing & Diagnostics",
                                        systemImage: "network.badge.shield.half.filled",
                                        font: .caption.weight(.semibold)
                                    )
                                }
                                .buttonStyle(.glass)
                                .tint(.orange)
                                .controlSize(.small)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                GlassEffectContainer(spacing: 10) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            refreshAllButton
                            sideloadIPAButton
                        }
                        VStack(spacing: 10) {
                            refreshAllButton
                            sideloadIPAButton
                        }
                    }
                }
            }
            .padding(14)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)
        }
    }

    private var refreshAllButton: some View {
        Button {
            Task { await performRefreshAll() }
        } label: {
            LCGlassButtonLabel(
                title: "Refresh All",
                systemImage: "arrow.triangle.2.circlepath",
                prominent: true,
                fillsWidth: true
            )
        }
        .buttonStyle(.glassProminent)
        .tint(.blue)
        .controlSize(.regular)
        .disabled(!signerManager.canRunDeviceTunnelOperation || signerManager.activeAccount == nil)
    }

    private var sideloadIPAButton: some View {
        Button {
            isChoosingIPA = true
        } label: {
            LCGlassButtonLabel(
                title: "Sideload IPA",
                systemImage: "plus.app",
                prominent: false,
                fillsWidth: true
            )
        }
        .buttonStyle(.glass)
        .tint(.blue)
        .controlSize(.regular)
        .disabled(!signerManager.canRunDeviceTunnelOperation || signerManager.activeAccount == nil)
    }

    // MARK: - Sideloaded Apps & Links

    private var sideloadedAppsSection: some View {
        Section("Sideloaded Apps (\(signerManager.sideloadedApps.count))") {
            if signerManager.sideloadedApps.isEmpty {
                Text("No sideloaded apps tracked yet. Refresh LiveContainer or sideload an IPA here.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(signerManager.sideloadedApps) { app in
                    SideloadedAppRow(
                        app: app,
                        isRefreshing: refreshingAppID == app.signedBundleID,
                        isRefreshDisabled: !signerManager.canRunDeviceTunnelOperation || signerManager.activeAccount == nil,
                        onRefresh: { Task { await performRefresh(app: app) } }
                    )
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if !app.isSelfLiveContainer {
                            Button(role: .destructive) { appToUninstall = app } label: {
                                Label("Uninstall", systemImage: "trash")
                            }
                            .disabled(!signerManager.canRunDeviceTunnelOperation)
                        }
                    }
                }
            }
        }
    }

    private var managementLinksSection: some View {
        let tools = signerManager.deviceToolsStatus
        let tunnelReady = signerManager.canRunDeviceTunnelOperation
        let jitState = LCBuiltInJITService.shared.state
        let jitDetail: String? = {
            if case .active = jitState { return "Active" }
            return tunnelReady ? nil : "Tunnel Needed"
        }()
        let jitDetailColor: Color = {
            if case .active = jitState { return .green }
            return tunnelReady ? .secondary : .orange
        }()
        return Section("Configuration & Tools") {
            NavigationLink(value: LCSelfSignerManager.HubSection.accounts) {
                hubLinkRow("person.2.fill", .blue, "Accounts & Teams", signerManager.accounts.isEmpty ? "Sign in" : "\(signerManager.accounts.count)")
            }
            NavigationLink(value: LCSelfSignerManager.HubSection.certificates) {
                hubLinkRow("checkmark.seal.fill", .green, "Certificates & Smart Anisette", signerManager.hostCertificateSummary.present ? "Synced" : "Setup")
            }
            NavigationLink(value: LCSelfSignerManager.HubSection.appIDs) {
                hubLinkRow("app.badge.checkmark.fill", .indigo, "App IDs & Quota", "\(signerManager.appIDs.count)")
            }
            if !signerManager.isSecondaryLiveContainer {
                NavigationLink {
                    LCInstallOnAnotherIPhoneView()
                } label: {
                    hubLinkRow("iphone.gen3.radiowaves.left.and.right", .blue, "lc.nearby.title".loc, "lc.nearby.another".loc)
                }
            }
            NavigationLink(value: LCSelfSignerManager.HubSection.pairing) {
                hubLinkRow("network.badge.shield.half.filled", .orange, "Pairing, WireGuard & Shortcuts", signerManager.pairingStatus.isPaired ? "Paired" : "Setup")
            }
            NavigationLink {
                LCSelfSignerJITLauncherView()
            } label: {
                hubLinkRow(
                    "bolt.circle.fill",
                    .yellow,
                    "JIT Debugger",
                    jitDetail,
                    detailColor: jitDetailColor
                )
            }
            NavigationLink(value: LCSelfSignerManager.HubSection.locationSimulation) {
                hubLinkRow(
                    "location.fill",
                    .teal,
                    "Location Simulation",
                    tools.isSimulatingLocation ? "Simulating" : (tunnelReady ? nil : "Tunnel Needed"),
                    detailColor: tools.isSimulatingLocation ? .green : (tunnelReady ? .secondary : .orange)
                )
            }
            NavigationLink(value: LCSelfSignerManager.HubSection.developerDiskImage) {
                hubLinkRow(
                    "externaldrive.badge.checkmark",
                    .purple,
                    "Developer Disk Image (DDI)",
                    tools.ddiMounted ? "Mounted" : (tunnelReady ? "Not Mounted" : "Tunnel Needed"),
                    detailColor: tools.ddiMounted ? .green : (tunnelReady ? .secondary : .orange)
                )
            }
        }
    }

    // MARK: - Helpers & Actions

    @ViewBuilder
    private func destinationView(for section: LCSelfSignerManager.HubSection) -> some View {
        switch section {
        case .overview: EmptyView()
        case .accounts: LCSelfSignerAccountsView()
        case .certificates: LCSelfSignerCertificatesView()
        case .appIDs: LCSelfSignerAppIDsView()
        case .pairing: LCSelfSignerPairingVPNView()
        case .locationSimulation: LCLocationSimulationView()
        case .developerDiskImage: LCSelfSignerDDIView()
        }
    }

    private func hubLinkRow(
        _ icon: String,
        _ color: Color,
        _ title: String,
        _ detail: String?,
        detailColor: Color = .secondary
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 29, height: 29)
                .background(color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityHidden(true)
            Text(title)
                .font(.body)
            Spacer(minLength: 8)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(detailColor)
            }
        }
    }

    private func dismissibleBanner(icon: String, color: Color, message: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(color).accessibilityHidden(true)
            Text(message).font(.footnote)
            Spacer(minLength: 6)
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Dismiss message")
        }
    }

    private func healthIcon(for health: LCSelfSignerHealth) -> String {
        switch health {
        case .ready: return "checkmark.shield.fill"
        case .attention: return "exclamationmark.shield.fill"
        case .expiredOrError: return "xmark.shield.fill"
        case .unconfigured: return "person.crop.circle.badge.questionmark"
        }
    }

    private func healthColor(for health: LCSelfSignerHealth) -> Color {
        switch health {
        case .ready: return .green
        case .attention: return .orange
        case .expiredOrError: return .red
        case .unconfigured: return .secondary
        }
    }

    private func healthTitle(for health: LCSelfSignerHealth) -> String {
        switch health {
        case .ready: return "Self-Signer Ready"
        case .attention: return "Attention Needed"
        case .expiredOrError: return "Action Required"
        case .unconfigured: return "Not Configured"
        }
    }

    private func performRefreshAll() async {
        isSelfReplaceInProgress = signerManager.sideloadedApps.contains(where: \.isSelfLiveContainer)
        defer { isSelfReplaceInProgress = false }
        do { _ = try await signerManager.refreshAll() }
        catch { signerManager.lastError = error.localizedDescription }
    }

    private func performRefresh(app: LCSideloadedAppRecord) async {
        refreshingAppID = app.signedBundleID
        isSelfReplaceInProgress = app.isSelfLiveContainer
        defer {
            refreshingAppID = nil
            isSelfReplaceInProgress = false
        }
        do { _ = try await signerManager.refreshApp(bundleID: app.signedBundleID) }
        catch { signerManager.lastError = error.localizedDescription }
    }

    private func uninstall(_ app: LCSideloadedAppRecord) async {
        do { try await signerManager.uninstallSideloadedApp(bundleID: app.signedBundleID) }
        catch { signerManager.lastError = error.localizedDescription }
    }

    private func handleIPAImport(_ result: Result<[URL], any Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            if url.lastPathComponent.localizedCaseInsensitiveContains("livecontainer") {
                pendingSelfUpgradeIPAURL = url
            } else {
                Task { await performSideload(from: url, isSelfUpgrade: false) }
            }
        case .failure(let error):
            signerManager.lastError = error.localizedDescription
        }
    }

    private func performSideload(from url: URL, isSelfUpgrade: Bool) async {
        isSelfReplaceInProgress = isSelfUpgrade
        defer { isSelfReplaceInProgress = false }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do { _ = try await signerManager.sideloadIPA(from: url) }
        catch { signerManager.lastError = error.localizedDescription }
    }
}

private struct SideloadedAppRow: View {
    let app: LCSideloadedAppRecord
    let isRefreshing: Bool
    let isRefreshDisabled: Bool
    let onRefresh: () -> Void

    var body: some View {
        let color: Color = app.isExpired ? .red : (app.isExpiringSoon ? .orange : .green)
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(app.displayName).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if app.isSelfLiveContainer {
                        LCStatusPill(text: "Host", tint: .blue, horizontalPadding: 6, verticalPadding: 2)
                    }
                }
                Text("v\(app.version) • \(app.signedBundleID)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 6)
            LCStatusPill(
                text: app.isExpired ? "Expired" : "\(app.daysRemaining)d",
                tint: color,
                font: .caption2.monospacedDigit().weight(.semibold),
                horizontalPadding: 8,
                verticalPadding: 3
            )
            Button(action: onRefresh) {
                if isRefreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise").font(.subheadline.weight(.semibold))
                }
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.small)
            .disabled(isRefreshDisabled || isRefreshing)
            .accessibilityLabel("Refresh \(app.displayName)")
        }
        .padding(.vertical, 3)
    }
}
