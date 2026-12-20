//
//  LCSelfSignerPairingVPNView.swift
//  LiveContainerSwiftUI
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Live pairing & loopback diagnostics, iOS 27 zero-computer self-pairing,
/// WireGuard Loopback export, pairing file import, and Shortcuts automation guide.
struct LCSelfSignerPairingVPNView: View {
    @Environment(\.openURL) private var openURL
    private let signerManager = LCSelfSignerManager.shared

    @State private var isImportingPairingFile = false
    @State private var isConfirmingRemovePairing = false
    @State private var exportedConfig: ExportedLoopbackFile?
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    private struct ExportedLoopbackFile: Identifiable {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        let status = signerManager.pairingStatus
        List {
            if let statusMessage {
                Section {
                    Label(statusMessage, systemImage: "checkmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.green)
                }
            }
            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            diagnosticsSection(status: status)
            inAppPairingSection
            loopbackAndPairingFilesSection(status: status)
            automationGuideSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Pairing & Loopback VPN")
        .navigationBarTitleDisplayMode(.inline)
        .task { await signerManager.refreshDiagnostics() }
        .refreshable { await signerManager.refreshDiagnostics() }
        .fileImporter(
            isPresented: $isImportingPairingFile,
            allowedContentTypes: [.propertyList, .item],
            allowsMultipleSelection: false
        ) { handlePairingImport($0) }
        .sheet(item: $exportedConfig) { item in
            LoopbackActivityShareSheet(items: [item.url])
                .presentationDetents([.medium, .large])
        }
        .confirmationDialog("Remove Pairing Files?", isPresented: $isConfirmingRemovePairing, titleVisibility: .visible) {
            Button("Remove Pairing Files", role: .destructive) {
                signerManager.removePairingFiles()
                statusMessage = "Pairing files removed."
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Pair this device again or re-import an .rppairing file before refreshing or sideloading apps.")
        }
    }

    // MARK: - Live Diagnostics

    private func diagnosticsSection(status: LCPairingStatus) -> some View {
        Section("Live Diagnostics") {
            if status.wireGuardPortOccupiedByOtherApp {
                warningRow(
                    icon: "exclamationmark.octagon.fill",
                    color: .red,
                    title: "UDP 127.0.0.1:51820 In Use",
                    detail: "Another app is holding the local WireGuard port. Swipe it away and retry."
                )
            }

            if status.isCellularOnly {
                warningRow(
                    icon: "antenna.radiowaves.left.and.right.slash",
                    color: .orange,
                    title: "Cellular Only — Wi-Fi Required",
                    detail: "iOS blocks local WireGuard pairing tunnels without Wi-Fi. Connect to Wi-Fi and retry."
                )
            } else if status.isOnWiFi {
                Label("Wi-Fi Active — Local Tunnel Eligible", systemImage: "wifi")
                    .font(.subheadline)
                    .foregroundStyle(.green)
            }

            LabeledContent("Pairing") {
                statusPill(pairingLabel(for: status.recordKind), color: status.isPaired ? .green : .orange)
            }
            LabeledContent("Loopback") {
                statusPill(loopbackLabel(for: status), color: status.loopbackActive ? .green : .secondary)
            }
            LabeledContent("Developer Mode") {
                let text = status.developerModeEnabled.map { $0 ? "Enabled" : "Disabled" } ?? "Unknown"
                let color: Color = status.developerModeEnabled == true ? .green : (status.developerModeEnabled == false ? .red : .secondary)
                statusPill(text, color: color)
            }
            if let name = status.deviceName, !name.isEmpty { LabeledContent("Device", value: name) }
            if let model = status.deviceModel, !model.isEmpty { LabeledContent("Model", value: model) }
            if let udid = status.deviceUDID, !udid.isEmpty {
                LabeledContent("UDID") {
                    Text(udid)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
        }
    }

    // MARK: - In-App iOS 27 Zero-Computer Self-Pairing

    private var inAppPairingSection: some View {
        Section {
            if signerManager.isPairingInProgress {
                VStack(spacing: 12) {
                    Text("Enter this 6-digit PIN in Settings")
                        .font(.subheadline.weight(.semibold))

                    HStack(spacing: 12) {
                        Text(formattedPIN(signerManager.livePairingPIN))
                            .font(.system(size: 32, weight: .bold, design: .monospaced))
                            .tracking(4)
                            .textSelection(.enabled)

                        if let pin = signerManager.livePairingPIN, !pin.isEmpty {
                            Button {
                                UIPasteboard.general.string = pin
                                statusMessage = "Copied pairing PIN."
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("Copy pairing PIN")
                        }
                    }
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    Text("Go to **Settings › Privacy & Security › Developer Mode › Pair with LiveContainer** and enter this PIN.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            Button {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    openURL(url)
                                }
                            } label: {
                                Label("Open Settings", systemImage: "gear")
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.borderedProminent)

                            Button(role: .destructive) {
                                Task { await signerManager.cancelInAppPairing() }
                            } label: {
                                Text("Cancel")
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                        }

                        VStack(spacing: 8) {
                            Button {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    openURL(url)
                                }
                            } label: {
                                Label("Open Settings", systemImage: "gear")
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.borderedProminent)

                            Button(role: .destructive) {
                                Task { await signerManager.cancelInAppPairing() }
                            } label: {
                                Text("Cancel")
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .padding(.vertical, 4)
            } else {
                Button {
                    Task { await startPairing() }
                } label: {
                    Label("Pair This Device (iOS 27+)", systemImage: "iphone.gen3.radiowaves.left.and.right")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
            }
        } header: {
            Text("In-App Zero-Computer Self-Pairing")
        } footer: {
            Text("On iOS 27+, LiveContainer pairs directly on-device over the loopback tunnel without a computer.")
        }
    }

    // MARK: - Loopback & Pairing Files

    private func loopbackAndPairingFilesSection(status: LCPairingStatus) -> some View {
        Section {
            Button {
                exportLoopbackConfig()
            } label: {
                Label("Export Loopback.conf", systemImage: "square.and.arrow.up")
                    .frame(minHeight: 44)
            }

            Button {
                isImportingPairingFile = true
            } label: {
                Label("Import Pairing File (.rppairing / .mobiledevicepairing)", systemImage: "doc.badge.plus")
                    .frame(minHeight: 44)
            }

            if status.isPaired {
                Button(role: .destructive) {
                    isConfirmingRemovePairing = true
                } label: {
                    Label("Remove Pairing Files", systemImage: "trash")
                        .frame(minHeight: 44)
                }
            }
        } header: {
            Text("Loopback VPN & Pairing Files")
        } footer: {
            Text("Import Loopback.conf into the free App Store WireGuard app (works alongside SideStore.conf).")
        }
    }

    // MARK: - Zero-Computer & Shortcuts Guide

    private var automationGuideSection: some View {
        Section("Zero-Computer Setup & Shortcuts") {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Bootstrap Options", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                    Text("• iOS 27+: Zero-computer bootstrap via siboot in a-Shell mini + WireGuard Loopback, then Pair This Device above.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("• iOS 26.4–26.x: Import a one-time .rppairing file once, then refresh fully on-device.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Label("3-Step Daily Shortcuts Automation", systemImage: "bolt.horizontal.circle.fill")
                        .font(.subheadline.weight(.semibold))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("1. Set VPN → Connect Loopback")
                        Text("2. Wait → 2 seconds")
                        Text("3. Refresh LiveContainer (App Intent)")
                    }
                    .font(.caption.monospaced())
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Helpers & Actions

    private func warningRow(icon: String, color: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(color).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(color)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func statusPill(_ title: String, color: Color) -> some View {
        LCStatusPill(
            text: title,
            tint: color,
            font: .caption.weight(.semibold),
            horizontalPadding: 8,
            verticalPadding: 3
        )
    }

    private func pairingLabel(for kind: LCPairingRecordKind) -> String {
        switch kind {
        case .none: return "Not Paired"
        case .rpPairing: return "RPPairing"
        case .lockdown: return "Lockdown"
        case .both: return "RPPairing + Lockdown"
        }
    }

    private func loopbackLabel(for status: LCPairingStatus) -> String {
        guard status.loopbackActive else { return "Inactive" }
        switch status.loopbackBackend {
        case .wireGuardReflector: return "WireGuard Reflector"
        case .localDevVPN: return "LocalDevVPN"
        case .none: return "Active"
        }
    }

    private func formattedPIN(_ pin: String?) -> String {
        guard let pin, !pin.isEmpty else { return "••••••" }
        return pin.count == 6 ? "\(pin.prefix(3)) \(pin.suffix(3))" : pin
    }

    private func startPairing() async {
        errorMessage = nil
        statusMessage = nil
        do { try await signerManager.startInAppPairing() }
        catch { errorMessage = error.localizedDescription }
    }

    private func exportLoopbackConfig() {
        errorMessage = nil
        statusMessage = nil
        do { exportedConfig = ExportedLoopbackFile(url: try signerManager.exportLoopbackConfigFile()) }
        catch { errorMessage = error.localizedDescription }
    }

    private func handlePairingImport(_ result: Result<[URL], any Error>) {
        errorMessage = nil
        statusMessage = nil
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let kind = try signerManager.importPairingFile(from: url)
                statusMessage = "Imported \(pairingLabel(for: kind)) pairing file."
            } catch {
                errorMessage = error.localizedDescription
            }
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }
}

private struct LoopbackActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
