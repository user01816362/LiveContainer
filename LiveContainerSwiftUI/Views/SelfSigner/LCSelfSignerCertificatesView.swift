//
//  LCSelfSignerCertificatesView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Manages LiveContainer host certificate sync, Apple Developer Portal certificates,
/// and Smart Anisette strategy configuration.
struct LCSelfSignerCertificatesView: View {
    private let signerManager = LCSelfSignerManager.shared

    @AppStorage(LCSelfSignerManager.refreshOnLaunchKey) private var refreshSessionOnLaunch = true
    @State private var certificateToRevoke: LCSignerCertificateRecord?
    @State private var isSyncingCert = false
    @State private var isRevokingCert = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var conflictRetry: (() async -> Void)?

    var body: some View {
        List {
            if let conflict = signerManager.certificateConflict {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.shield.fill")
                                .foregroundStyle(.orange)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("A signing certificate already exists")
                                    .font(.subheadline.weight(.semibold))
                                Text(conflict.message)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text("Revoking is permanent: apps signed with that certificate stop launching until re-signed. Choose a certificate to revoke below, then the interrupted operation continues.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Button {
                            Task { await startConflictRevoke(conflict) }
                        } label: {
                            LCGlassButtonLabel(
                                title: "Revoke and retry",
                                systemImage: "arrow.clockwise.circle",
                                prominent: true,
                                fillsWidth: true,
                                isBusy: isRevokingCert
                            )
                        }
                        .buttonStyle(.glassProminent)
                        .tint(.orange)
                        .controlSize(.large)
                    }
                }
            }

            if let statusMessage {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityHidden(true)
                        Text(statusMessage)
                            .font(.footnote)
                            .foregroundStyle(.green)
                        Spacer(minLength: 6)
                        Button {
                            self.statusMessage = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Dismiss status")
                    }
                }
            }

            if let errorMessage {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .accessibilityHidden(true)
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                        Spacer(minLength: 6)
                        Button {
                            self.errorMessage = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Dismiss error")
                    }
                }
            }

            hostKeychainSyncSection
            portalCertificatesSection
            smartAnisetteSection
            signingPreferencesSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Certificates & Anisette")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await reloadCertificates()
        }
        .task {
            if signerManager.certificates.isEmpty && signerManager.activeAccount != nil && !signerManager.isBusy {
                await reloadCertificates()
            }
        }
        .alert("Revoke Certificate?", item: $certificateToRevoke) { cert in
            Button("Revoke Certificate", role: .destructive) {
                Task {
                    let retry = conflictRetry
                    conflictRetry = nil
                    await revoke(cert)
                    guard signerManager.certificateConflict != nil else { return }
                    signerManager.certificateConflict = nil
                    if let retry { await retry() }
                }
            }
            Button("Cancel", role: .cancel) {
                conflictRetry = nil
            }
        } message: { cert in
            if cert.isXcodeManaged {
                Text("'\(cert.name)' is Xcode-managed and is never automatically revoked by LiveContainer. Revoking it may invalidate apps signed from Xcode on \(cert.machineName).")
            } else {
                Text("Revoking '\(cert.name)' (\(cert.serialNumber)) will invalidate apps signed with it until they are re-signed.")
            }
        }
    }

    // MARK: - Host Keychain Sync Card

    private var hostKeychainSyncSection: some View {
        let summary = signerManager.hostCertificateSummary
        return Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: summary.present ? "checkmark.seal.fill" : "exclamationmark.shield.fill")
                        .font(.title2)
                        .foregroundStyle(summary.present ? .green : .orange)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(summary.present ? "JIT-less Certificate Synced" : "Host Certificate Not Synced")
                            .font(.headline)
                        Text("Shared with JIT-less launcher, Modules, and Studio binary signing.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if summary.present {
                    VStack(alignment: .leading, spacing: 4) {
                        if let teamID = summary.teamID {
                            LabeledContent("Team ID") {
                                Text(teamID)
                                    .font(.caption.monospaced())
                            }
                        }
                        if let expiresAt = summary.expiresAt {
                            LabeledContent("Expires") {
                                Text(expiresAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption)
                            }
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)

            GlassEffectContainer(spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        syncCertButton
                        regenerateCertButton
                    }
                    VStack(spacing: 10) {
                        syncCertButton
                        regenerateCertButton
                    }
                }
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            .listRowSeparator(.hidden)
        } header: {
            Text("LiveContainer Host Keychain")
        }
    }

    private var syncCertButton: some View {
        Button {
            Task { await syncCertificate(forceRegenerate: false) }
        } label: {
            LCGlassButtonLabel(
                title: "Sync Cert",
                systemImage: "arrow.triangle.2.circlepath",
                prominent: true,
                fillsWidth: true,
                isBusy: isSyncingCert
            )
        }
        .buttonStyle(.glassProminent)
        .tint(.blue)
        .controlSize(.regular)
        .disabled(isSyncingCert || signerManager.activeAccount == nil)
    }

    private var regenerateCertButton: some View {
        Button {
            Task { await syncCertificate(forceRegenerate: true) }
        } label: {
            LCGlassButtonLabel(
                title: "Regenerate",
                systemImage: "key.radiowaves.forward",
                prominent: false,
                fillsWidth: true
            )
        }
        .buttonStyle(.glass)
        .tint(.blue)
        .controlSize(.regular)
        .disabled(isSyncingCert || signerManager.activeAccount == nil)
    }

    // MARK: - Portal Certificates

    private var portalCertificatesSection: some View {
        Section {
            if signerManager.certificates.isEmpty {
                Text(signerManager.activeAccount == nil
                     ? "Sign in with an Apple Account to view development certificates."
                     : "No development certificates found. Pull to refresh or sync to create one.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(signerManager.certificates) { cert in
                    CertificateRow(cert: cert, isRevoking: isRevokingCert) {
                        certificateToRevoke = cert
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            certificateToRevoke = cert
                        } label: {
                            Label("Revoke", systemImage: "trash")
                        }
                        .disabled(isRevokingCert)
                    }
                }
            }
        } header: {
            Text("Apple Developer Portal Certificates")
        } footer: {
            Text("Xcode-managed certificates are protected and never automatically revoked. Swipe or use the actions menu only when you intentionally want to free a slot.")
        }
    }

    // MARK: - Smart Anisette

    private var smartAnisetteSection: some View {
        let customURLError = signerManager.validateCustomAnisetteURL(signerManager.settings.customAnisetteURL)
        return Section {
            Picker("Anisette Mode", selection: anisetteStrategyBinding) {
                ForEach(LCAnisetteStrategy.allCases) { strategy in
                    Text(strategy.displayName).tag(strategy)
                }
            }

            Picker("Anisette Server", selection: anisetteServerBinding) {
                Text("Auto").tag(LCAnisetteServerChoice.auto)
                ForEach(LCAnisetteDefaults.defaultServers.filter(\.isEnabled)) { server in
                    Text(server.name).tag(LCAnisetteServerChoice.server(server.url))
                }
                Text("Custom URL").tag(LCAnisetteServerChoice.custom)
            }

            if signerManager.settings.anisetteStrategy == .remoteOnly {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                    Text("Remote Only disables On-Device Anisette (ODA) fallback. Refreshing or signing will fail if all remote Anisette v3 servers are offline or unreachable.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }

            VStack(alignment: .leading, spacing: 4) {
                TextField("Custom Anisette URL (optional)", text: customAnisetteURLBinding)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                if let customURLError {
                    Label(customURLError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            if let source = signerManager.lastAnisetteSource ?? signerManager.settings.lastWorkingAnisetteURL,
               !source.isEmpty {
                LabeledContent("Last Working Source") {
                    Text(source)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        } header: {
            Text("Smart Anisette")
        } footer: {
            Text("\(signerManager.settings.anisetteStrategy.summary) Smart Hybrid uses 0 MB idle RAM by querying fast remote Mac/Windows Anisette v3 servers first, and automatically falls back to On-Device Anisette (ODA) if remote servers are unreachable.")
        }
    }

    // MARK: - Signing Preferences

    private var signingPreferencesSection: some View {
        Section {
            Toggle(isOn: $refreshSessionOnLaunch) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Refresh signing session on launch")
                    Text("Check the active account each time LiveContainer starts. With automatic renewal enabled, renew expired sessions or those expiring within 10 minutes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle(isOn: preferProfileOnlyRefreshBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Fast Profile-Only Refresh (<5s)")
                    Text("Renews provisioning profiles without re-signing binaries when the certificate has not changed.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if signerManager.hasMismatchedCertSerialForProfileOnlyRefresh {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                    Text("One or more sideloaded apps were signed with a different certificate serial than your active certificate. Those apps will automatically perform a full re-sign on the next refresh.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                .padding(.vertical, 2)
            }

            Toggle(isOn: stripWatchAppsOnSignBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Strip Watch Apps When Signing")
                    Text("Removes embedded WatchKit companions to conserve free team App ID quota.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Signing Preferences")
        }
    }

    // MARK: - Bindings & Actions

    private enum LCAnisetteServerChoice: Hashable {
        case auto
        case server(String)
        case custom
    }

    private var anisetteServerBinding: Binding<LCAnisetteServerChoice> {
        Binding(
            get: {
                guard let preferred = signerManager.settings.preferredAnisetteServerURL,
                      !preferred.isEmpty else { return .auto }
                if LCAnisetteDefaults.defaultServers.contains(where: {
                    $0.url.caseInsensitiveCompare(preferred) == .orderedSame
                }) {
                    return .server(preferred)
                }
                return .custom
            },
            set: { choice in
                signerManager.updateSettings { settings in
                    switch choice {
                    case .auto:
                        settings.preferredAnisetteServerURL = nil
                    case .server(let url):
                        settings.preferredAnisetteServerURL = url
                    case .custom:
                        settings.preferredAnisetteServerURL = settings.customAnisetteURL.isEmpty
                            ? nil : settings.customAnisetteURL
                    }
                }
            }
        )
    }

    private var preferProfileOnlyRefreshBinding: Binding<Bool> {
        Binding(
            get: { signerManager.settings.preferProfileOnlyRefresh },
            set: { newValue in
                signerManager.updateSettings { $0.preferProfileOnlyRefresh = newValue }
            }
        )
    }

    private var stripWatchAppsOnSignBinding: Binding<Bool> {
        Binding(
            get: { signerManager.settings.stripWatchAppsOnSign },
            set: { newValue in
                signerManager.updateSettings { $0.stripWatchAppsOnSign = newValue }
            }
        )
    }

    private var anisetteStrategyBinding: Binding<LCAnisetteStrategy> {
        Binding(
            get: { signerManager.settings.anisetteStrategy },
            set: { newValue in
                signerManager.updateSettings { $0.anisetteStrategy = newValue }
            }
        )
    }

    private var customAnisetteURLBinding: Binding<String> {
        Binding(
            get: { signerManager.settings.customAnisetteURL },
            set: { newValue in
                signerManager.updateSettings { $0.customAnisetteURL = newValue }
            }
        )
    }

    private func syncCertificate(forceRegenerate: Bool) async {
        guard !isSyncingCert else { return }
        isSyncingCert = true
        errorMessage = nil
        statusMessage = nil
        defer { isSyncingCert = false }

        do {
            statusMessage = try await signerManager.syncJITLessCertificateNow(forceRegenerate: forceRegenerate)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func startConflictRevoke(
        _ conflict: LCSelfSignerManager.LCCertificateConflict
    ) async {
        if signerManager.certificates.isEmpty {
            await reloadCertificates()
        }
        // Prefer a non-Xcode certificate, as the portal service does.
        guard let cert = signerManager.certificates.first(where: { !$0.isXcodeManaged })
                ?? signerManager.certificates.first else {
            errorMessage = "No certificates were loaded. Pull to refresh and try again."
            return
        }
        conflictRetry = conflict.retry
        certificateToRevoke = cert
    }

    private func revoke(_ cert: LCSignerCertificateRecord) async {
        guard !isRevokingCert else { return }
        isRevokingCert = true
        errorMessage = nil
        statusMessage = nil
        defer { isRevokingCert = false }

        do {
            try await signerManager.revokeCertificate(serial: cert.serialNumber)
            statusMessage = "Revoked certificate \(cert.serialNumber)."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func reloadCertificates() async {
        errorMessage = nil
        do {
            try await signerManager.reloadPortalMetadata()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct CertificateRow: View {
    let cert: LCSignerCertificateRecord
    let isRevoking: Bool
    let onRevokeTap: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(cert.name)
                        .font(.subheadline.weight(.semibold))
                    if !cert.machineName.isEmpty {
                        Text(cert.machineName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Menu {
                    Button("Revoke Certificate", systemImage: "trash", role: .destructive, action: onRevokeTap)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .disabled(isRevoking)
                .accessibilityLabel("More options for \(cert.name)")
            }

            HStack(spacing: 6) {
                if cert.isLocalKeyAvailable {
                    LCStatusPill(text: "Local Key Available", tint: .green)
                }
                if cert.isXcodeManaged {
                    LCStatusPill(text: "Xcode-Managed", tint: .indigo)
                }
            }

            HStack {
                Text("Serial: \(cert.serialNumber)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if let expiry = cert.expirationDate {
                    Text("Exp \(expiry.formatted(date: .abbreviated, time: .omitted))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
