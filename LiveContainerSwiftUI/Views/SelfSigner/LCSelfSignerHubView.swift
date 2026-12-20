//
//  LCSelfSignerHubView.swift
//  LiveContainerSwiftUI
//

import SwiftUI
import UniformTypeIdentifiers

/// Main Liquid Glass Account & Self-Signer Hub sheet.
struct LCSelfSignerHubView: View {
    @Bindable private var signerManager = LCSelfSignerManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var navigationPath: [LCSelfSignerManager.HubSection] = []
    @State private var isChoosingIPA = false
    @State private var appToUninstall: LCSideloadedAppRecord?
    @State private var refreshingAppID: String?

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
                if let notice = signerManager.lastNotice, !notice.isEmpty {
                    Section {
                        dismissibleBanner(icon: "checkmark.circle.fill", color: .green, message: notice) {
                            signerManager.lastNotice = nil
                        }
                    }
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
        .sheet(isPresented: $signerManager.isSignInSheetPresented) {
            LCSelfSignerSignInSheet()
        }
        .fileImporter(isPresented: $isChoosingIPA, allowedContentTypes: [.ipa, .tipa], allowsMultipleSelection: false) {
            handleIPAImport($0)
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
                        Button("Sign In") { signerManager.isSignInSheetPresented = true }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }

                ScrollView(.horizontal) {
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
                }
                .scrollIndicators(.hidden)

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
                    }
                    .padding(10)
                    .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                HStack(spacing: 10) {
                    Button {
                        Task { await performRefreshAll() }
                    } label: {
                        Label("Refresh All", systemImage: "arrow.triangle.2.circlepath")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(signerManager.isBusy || signerManager.activeAccount == nil)

                    Button {
                        isChoosingIPA = true
                    } label: {
                        Label("Sideload IPA", systemImage: "plus.app")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .disabled(signerManager.isBusy || signerManager.activeAccount == nil)
                }
            }
            .padding(14)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)
        }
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
                        isGlobalBusy: signerManager.isBusy,
                        onRefresh: { Task { await performRefresh(app: app) } }
                    )
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if !app.isSelfLiveContainer {
                            Button(role: .destructive) { appToUninstall = app } label: {
                                Label("Uninstall", systemImage: "trash")
                            }
                            .disabled(signerManager.isBusy)
                        }
                    }
                }
            }
        }
    }

    private var managementLinksSection: some View {
        Section("Configuration & Tools") {
            NavigationLink(value: LCSelfSignerManager.HubSection.accounts) {
                hubLinkRow("person.2.fill", .blue, "Accounts & Teams", signerManager.accounts.isEmpty ? "Sign in" : "\(signerManager.accounts.count)")
            }
            NavigationLink(value: LCSelfSignerManager.HubSection.certificates) {
                hubLinkRow("checkmark.seal.fill", .green, "Certificates & Smart Anisette", signerManager.hostCertificateSummary.present ? "Synced" : "Setup")
            }
            NavigationLink(value: LCSelfSignerManager.HubSection.appIDs) {
                hubLinkRow("app.badge.checkmark.fill", .indigo, "App IDs & Quota", "\(signerManager.appIDs.count)")
            }
            NavigationLink(value: LCSelfSignerManager.HubSection.pairing) {
                hubLinkRow("network.badge.shield.half.filled", .orange, "Pairing, WireGuard & Shortcuts", signerManager.pairingStatus.isPaired ? "Paired" : "Setup")
            }
            NavigationLink(value: LCSelfSignerManager.HubSection.deviceTools) {
                hubLinkRow("wrench.and.screwdriver.fill", .purple, "Device Tools (DDI & Location)", signerManager.deviceToolsStatus.ddiMounted ? "DDI Ready" : nil)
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
        case .deviceTools: LCSelfSignerDeviceToolsView()
        }
    }

    private func hubLinkRow(_ icon: String, _ color: Color, _ title: String, _ detail: String?) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityHidden(true)
            Text(title).font(.subheadline.weight(.medium))
            Spacer(minLength: 8)
            if let detail, !detail.isEmpty {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: 36)
    }

    private func dismissibleBanner(icon: String, color: Color, message: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(color).accessibilityHidden(true)
            Text(message).font(.footnote)
            Spacer(minLength: 6)
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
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
        do { _ = try await signerManager.refreshAll() }
        catch { signerManager.lastError = error.localizedDescription }
    }

    private func performRefresh(app: LCSideloadedAppRecord) async {
        refreshingAppID = app.signedBundleID
        defer { refreshingAppID = nil }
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
            Task {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do { _ = try await signerManager.sideloadIPA(from: url) }
                catch { signerManager.lastError = error.localizedDescription }
            }
        case .failure(let error):
            signerManager.lastError = error.localizedDescription
        }
    }
}

private struct SideloadedAppRow: View {
    let app: LCSideloadedAppRecord
    let isRefreshing: Bool
    let isGlobalBusy: Bool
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
                Group {
                    if isRefreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise").font(.subheadline.weight(.semibold))
                    }
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isGlobalBusy || isRefreshing)
            .accessibilityLabel("Refresh \(app.displayName)")
        }
        .padding(.vertical, 3)
    }
}
