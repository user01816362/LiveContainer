//
//  LCSelfSignerAppIDsView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Displays Apple Developer App IDs, the 7-day rolling free team quota meter,
/// and the Reuse Main App ID optimization toggle.
struct LCSelfSignerAppIDsView: View {
    private let signerManager = LCSelfSignerManager.shared

    @State private var searchText = ""
    @State private var errorMessage: String?
    @State private var capabilityResults: [LCPortalCapabilityResult] = []
    @State private var capabilityBusy = false

    private let freeTeamAppIDLimit = 10

    private var filteredAppIDs: [LCSignerAppIDRecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return signerManager.appIDs }
        return signerManager.appIDs.filter { appID in
            appID.name.localizedCaseInsensitiveContains(query) ||
            appID.bundleIdentifier.localizedCaseInsensitiveContains(query)
        }
    }

    private var isPaidTeam: Bool {
        signerManager.activeAccount?.isPaidTeam ?? false
    }

    private var activeQuotaCount: Int {
        signerManager.appIDs.filter { !$0.isWildcard }.count
    }

    private var quotaTint: Color {
        if activeQuotaCount >= 9 { return .red }
        if activeQuotaCount >= 7 { return .orange }
        return .green
    }

    var body: some View {
        List {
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

            quotaSection
            portalCapabilitiesSection
            registeredAppIDsSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("App IDs & Quota")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search App IDs or bundle IDs")
        .refreshable {
            await reloadAppIDs()
        }
        .task {
            if signerManager.appIDs.isEmpty && signerManager.activeAccount != nil && !signerManager.isBusy {
                await reloadAppIDs()
            }
        }
    }

    private var quotaSection: some View {
        Section {
            if isPaidTeam {
                HStack(spacing: 12) {
                    Image(systemName: "infinity.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.blue)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Paid Developer Team")
                            .font(.headline)
                        Text("Unlimited App IDs with 1-year provisioning profiles (\(signerManager.appIDs.count) registered).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    let clamped = min(activeQuotaCount, freeTeamAppIDLimit)
                    Gauge(value: Double(clamped), in: 0...Double(freeTeamAppIDLimit)) {
                        HStack {
                            Text("7-Day Free App ID Quota")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Text("\(activeQuotaCount) / \(freeTeamAppIDLimit)")
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .foregroundStyle(quotaTint)
                        }
                    }
                    .tint(quotaTint)

                    Text("Free Personal Teams may register up to 10 App IDs per rolling 7-day window. Unused IDs expire automatically after 7 days.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            Toggle(isOn: reuseMainAppIDBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Reuse Main App ID")
                    Text("Minimizes new App ID registrations when signing compatible updates.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Quota & Optimization")
        }
    }

    private var portalCapabilitiesSection: some View {
        Section {
            Button {
                Task { await enableRecommendedCapabilities() }
            } label: {
                HStack {
                    if capabilityBusy {
                        ProgressView().controlSize(.small)
                    }
                    Text("Enable Recommended Capabilities")
                }
            }
            .disabled(capabilityBusy || signerManager.activeAccount == nil || signerManager.isBusy)

            ForEach(capabilityResults) { result in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: result.enabled ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(result.enabled ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(result.capability.displayName)
                            .font(.subheadline)
                        if let message = result.message {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
        } header: {
            Text("Portal Capabilities")
        } footer: {
            Text("Enables Increased Memory Limit, Extended Virtual Addressing, Increased Debugging Memory Limit, and App Groups on LiveContainer's App ID via Apple's Developer Portal. Capabilities only appear in newly issued provisioning profiles, so refresh/re-sign LiveContainer afterward and verify in JIT-less Diagnose. Full 128-container keychain separation additionally requires the 129 keychain access groups from entitlements.xml (or a wildcard Team ID App ID); Apple's profile is an allowlist, never a wildcard code signature.")
        }
    }

    private func enableRecommendedCapabilities() async {
        errorMessage = nil
        capabilityBusy = true
        defer { capabilityBusy = false }
        do {
            let bundleID = Bundle.main.bundleIdentifier ?? ""
            capabilityResults = try await signerManager.enablePortalCapabilities(bundleID: bundleID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private var registeredAppIDsSection: some View {
        Section {
            if filteredAppIDs.isEmpty {
                if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView(
                        "No App IDs",
                        systemImage: "app.badge",
                        description: Text("No registered App IDs cached. Pull down to refresh from Apple Developer Portal.")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    ContentUnavailableView.search(text: searchText)
                        .listRowBackground(Color.clear)
                }
            } else {
                ForEach(filteredAppIDs) { appID in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(appID.name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if appID.isWildcard {
                                LCStatusPill(text: "Wildcard", tint: .blue)
                            }
                        }

                        Text(appID.bundleIdentifier)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if let expirationDate = appID.expirationDate {
                            Text("Expires \(expirationDate.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        } header: {
            Text("Registered App IDs (\(filteredAppIDs.count))")
        }
    }

    private var reuseMainAppIDBinding: Binding<Bool> {
        Binding(
            get: { signerManager.settings.reuseMainAppIDWhenPossible },
            set: { newValue in
                signerManager.updateSettings { $0.reuseMainAppIDWhenPossible = newValue }
            }
        )
    }

    private func reloadAppIDs() async {
        errorMessage = nil
        do {
            try await signerManager.reloadPortalMetadata()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
