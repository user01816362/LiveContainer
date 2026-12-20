//
//  LCSelfSignerDDIView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Dedicated Cryptex1 Developer Disk Image (DDI) status, download/mount, and cache management view.
struct LCSelfSignerDDIView: View {
    private let signerManager = LCSelfSignerManager.shared

    @State private var isMountingDDI = false
    @State private var isUpdatingDDI = false
    @State private var isClearingCache = false
    @State private var isConfirmingClearCache = false
    @State private var cacheSizeBytes: Int64 = 0

    var body: some View {
        let tools = signerManager.deviceToolsStatus
        let pairing = signerManager.pairingStatus
        let hasCache = tools.ddiCachedLocally || cacheSizeBytes > 0

        List {
            statusSection(tools: tools, pairing: pairing, hasCache: hasCache)
            mountActionSection(tools: tools, pairing: pairing)
            cacheManagementSection(hasCache: hasCache)
        }
        .listStyle(.insetGrouped)
        .tint(.blue)
        .scrollBounceBehavior(.basedOnSize)
        .navigationTitle("Developer Disk Image")
        .toolbarTitleDisplayMode(.inline)
        .task {
            await refreshAll()
        }
        .refreshable {
            await refreshAll()
        }
        .confirmationDialog(
            "Clear Local DDI Cache?",
            isPresented: $isConfirmingClearCache,
            titleVisibility: .visible
        ) {
            Button("Clear Local Cache", role: .destructive) {
                Task { await clearLocalCache() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the downloaded Cryptex1 restore assets from on-device storage. Any currently mounted image remains active until the device restarts.")
        }
    }

    // MARK: - Sections

    private func statusSection(
        tools: LCDeviceToolsStatus,
        pairing: LCPairingStatus,
        hasCache: Bool
    ) -> some View {
        Section("Status") {
            LabeledContent("Mount Status") {
                LCStatusPill(
                    text: tools.ddiMounted ? "Mounted" : "Not Mounted",
                    systemImage: tools.ddiMounted ? "checkmark.circle.fill" : "exclamationmark.circle",
                    tint: tools.ddiMounted ? .green : .orange,
                    font: .caption.weight(.semibold),
                    horizontalPadding: 8,
                    verticalPadding: 3
                )
            }

            if let version = tools.ddiVersion, !version.isEmpty {
                LabeledContent("Image Version", value: version)
            }

            LabeledContent("iOS Build") {
                Text(ProcessInfo.processInfo.operatingSystemVersionString)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }

            LabeledContent("Local Cache") {
                if hasCache {
                    Text(formattedCacheSize)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text("Not Cached")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent("Pairing & Loopback") {
                LCStatusPill(
                    text: readinessText(for: pairing),
                    systemImage: readinessIcon(for: pairing),
                    tint: readinessColor(for: pairing),
                    font: .caption.weight(.semibold),
                    horizontalPadding: 8,
                    verticalPadding: 3
                )
            }

            if !pairing.isPaired || !pairing.loopbackActive {
                NavigationLink {
                    LCSelfSignerPairingVPNView()
                } label: {
                    Label(
                        pairing.isPaired ? "Configure Loopback VPN" : "Pair This Device",
                        systemImage: "network.badge.shield.half.filled"
                    )
                    .font(.subheadline.weight(.medium))
                }
            }
        }
    }

    private func mountActionSection(
        tools: LCDeviceToolsStatus,
        pairing: LCPairingStatus
    ) -> some View {
        let canRunDDIAction = signerManager.canRunDeviceTunnelOperation
            && !isMountingDDI
            && !isUpdatingDDI
            && !isClearingCache
        return Section {
            VStack(spacing: 12) {
                if !signerManager.canRunDeviceTunnelOperation && !isMountingDDI && !isUpdatingDDI {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 6) {
                            Text(
                                signerManager.deviceTunnelBlockingReason
                                    ?? "Pair this device and connect Loopback VPN on Wi-Fi before mounting the Developer Disk Image."
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)

                            if !signerManager.isBusy && !signerManager.isPairingInProgress {
                                NavigationLink {
                                    LCSelfSignerPairingVPNView()
                                } label: {
                                    LCGlassButtonLabel(
                                        title: "Open Pairing & Loopback",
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
                    .padding(12)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                if isMountingDDI || isUpdatingDDI || (signerManager.isBusy && !signerManager.busyMessage.isEmpty) {
                    VStack(alignment: .leading, spacing: 6) {
                        if signerManager.busyProgress > 0 {
                            ProgressView(value: min(max(signerManager.busyProgress, 0), 1))
                                .tint(.blue)
                        } else {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(signerManager.busyMessage.isEmpty ? "Preparing Developer Disk Image…" : signerManager.busyMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                GlassEffectContainer(spacing: 10) {
                    VStack(spacing: 10) {
                        Button {
                            Task { await mountDDI() }
                        } label: {
                            LCGlassButtonLabel(
                                title: isMountingDDI
                                    ? "Mounting DDI…"
                                    : (tools.ddiMounted ? "Verify & Mount DDI" : "Download & Mount DDI"),
                                systemImage: tools.ddiMounted
                                    ? "arrow.triangle.2.circlepath.circle.fill"
                                    : "externaldrive.badge.checkmark",
                                prominent: true,
                                fillsWidth: true,
                                isBusy: isMountingDDI
                            )
                        }
                        .buttonStyle(.glassProminent)
                        .tint(.blue)
                        .controlSize(.regular)
                        .disabled(!canRunDDIAction)

                        Button {
                            Task { await updateCachedDDI() }
                        } label: {
                            LCGlassButtonLabel(
                                title: isUpdatingDDI ? "Updating Cached DDI…" : "Update Cached DDI",
                                systemImage: "arrow.down.circle.fill",
                                prominent: false,
                                fillsWidth: true,
                                isBusy: isUpdatingDDI
                            )
                        }
                        .buttonStyle(.glass)
                        .tint(.blue)
                        .controlSize(.regular)
                        .disabled(!canRunDDIAction)
                    }
                }
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)
        }
    }

    private func cacheManagementSection(hasCache: Bool) -> some View {
        Section {
            Button(role: .destructive) {
                isConfirmingClearCache = true
            } label: {
                HStack(spacing: 8) {
                    if isClearingCache {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "trash")
                    }
                    Text("Clear Local DDI Cache")
                    Spacer(minLength: 8)
                    if hasCache && !isClearingCache {
                        Text(formattedCacheSize)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(!hasCache || isClearingCache || isMountingDDI || isUpdatingDDI || signerManager.isBusy || signerManager.isPairingInProgress)
        } header: {
            Text("Storage")
        } footer: {
            Text("The Cryptex1 Developer Disk Image enables system-wide Location Simulation and developer services over the local loopback tunnel. Location Simulation also downloads and mounts it automatically when needed.")
        }
    }

    // MARK: - Formatting & Readiness Helpers

    private var formattedCacheSize: String {
        guard cacheSizeBytes > 0 else { return "Cached On-Device" }
        return ByteCountFormatter.string(fromByteCount: cacheSizeBytes, countStyle: .file)
    }

    private func readinessText(for pairing: LCPairingStatus) -> String {
        if !pairing.isPaired { return "Not Paired" }
        if pairing.loopbackActive { return "Ready" }
        return "Loopback Off"
    }

    private func readinessIcon(for pairing: LCPairingStatus) -> String {
        if !pairing.isPaired { return "link.badge.plus" }
        if pairing.loopbackActive { return "checkmark.shield.fill" }
        return "exclamationmark.triangle"
    }

    private func readinessColor(for pairing: LCPairingStatus) -> Color {
        if pairing.isPaired && pairing.loopbackActive { return .green }
        return .orange
    }

    // MARK: - Actions

    private func refreshAll() async {
        await signerManager.refreshDiagnostics()
        await signerManager.refreshDeviceToolsStatus()
        cacheSizeBytes = await LCSelfSignerDeviceToolsService.shared.ddiCacheSizeBytes()
    }

    private func mountDDI() async {
        guard !isMountingDDI else { return }
        isMountingDDI = true
        defer { isMountingDDI = false }

        do {
            _ = try await signerManager.mountDDI()
            cacheSizeBytes = await LCSelfSignerDeviceToolsService.shared.ddiCacheSizeBytes()
        } catch {
            // Failure banner is published by signerManager.mountDDI().
        }
    }

    private func updateCachedDDI() async {
        guard !isUpdatingDDI else { return }
        isUpdatingDDI = true
        defer { isUpdatingDDI = false }

        await signerManager.updateAndRemountDDI()
        cacheSizeBytes = await LCSelfSignerDeviceToolsService.shared.ddiCacheSizeBytes()
    }

    private func clearLocalCache() async {
        guard !isClearingCache else { return }
        isClearingCache = true
        defer { isClearingCache = false }

        do {
            try await LCSelfSignerDeviceToolsService.shared.clearLocalDDICache()
            await signerManager.refreshDeviceToolsStatus()
            cacheSizeBytes = await LCSelfSignerDeviceToolsService.shared.ddiCacheSizeBytes()
            signerManager.activeResultBanner = LCResultBannerPayload(
                style: .success,
                title: "DDI Cache Cleared",
                detail: "Removed downloaded Cryptex1 restore assets from on-device storage.",
                autoDismissAfter: .seconds(4.5)
            )
        } catch {
            signerManager.activeResultBanner = LCResultBannerPayload(
                style: .failure,
                title: "Clear Cache Failed",
                detail: error.localizedDescription,
                autoDismissAfter: nil
            )
        }
    }
}
