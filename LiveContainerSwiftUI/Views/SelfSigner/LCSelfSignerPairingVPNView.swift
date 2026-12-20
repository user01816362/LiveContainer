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
    private let signerManager = LCSelfSignerManager.shared
    private let pipController = LCSelfSignerPairingPiPController.shared

    @State private var isImportingPairingFile = false
    @State private var isConfirmingRemovePairing = false
    @State private var exportedConfig: ExportedLoopbackFile?
    @State private var errorMessage: String?
    @State private var didCopyPIN = false

    private struct ExportedLoopbackFile: Identifiable {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        let status = signerManager.pairingStatus
        List {
            if let errorMessage {
                Section {
                    dismissibleBanner(
                        icon: "exclamationmark.triangle.fill",
                        color: .red,
                        message: errorMessage
                    ) {
                        self.errorMessage = nil
                    }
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
            if signerManager.isBusy && !signerManager.isPairingInProgress {
                warningRow(
                    icon: "hourglass.circle.fill",
                    color: .orange,
                    title: "Self-Signer Operation In Progress",
                    detail: signerManager.busyMessage.isEmpty
                        ? "Wait for the current Self-Signer operation to complete before starting pairing or modifying pairing files."
                        : "\(signerManager.busyMessage) Wait for it to finish before starting pairing."
                )
            }

            if !signerManager.pairingStatus.isOnWiFi {
                warningRow(
                    icon: "wifi.exclamationmark",
                    color: .orange,
                    title: "Wi-Fi Required for Initial Pairing",
                    detail: "Connect to any Wi-Fi network so iOS Settings can discover LiveContainer via Bonjour under Privacy & Security › Developer Mode."
                )
            }

            if signerManager.isPairingInProgress {
                activePairingCard
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            } else {
                Button {
                    Task { await startPairing() }
                } label: {
                    LCGlassButtonLabel(
                        title: "Pair This Device (iOS 27+)",
                        systemImage: "iphone.gen3.radiowaves.left.and.right",
                        prominent: true,
                        fillsWidth: true,
                        font: .headline
                    )
                }
                .buttonStyle(.glassProminent)
                .tint(.blue)
                .controlSize(.large)
                .disabled(signerManager.isBusy)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            }
        } header: {
            Text("In-App Zero-Computer Self-Pairing")
        } footer: {
            Text("On iOS 27+, LiveContainer advertises as a local Mac pairing host over Wi-Fi Bonjour (requires Wi-Fi and Local Network permission).")
        }
    }

    private var activePairingCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.blue)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Device Pairing PIN")
                        .font(.headline)
                    Text(pipController.isPiPActive ? "Floating PIN active over other apps" : "Enter this 6-digit PIN in Settings")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                if let pin = signerManager.livePairingPIN, !pin.isEmpty {
                    Button {
                        copyPIN(pin)
                    } label: {
                        Image(systemName: didCopyPIN ? "checkmark" : "doc.on.doc")
                            .font(.subheadline.weight(.semibold))
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .controlSize(.small)
                    .accessibilityLabel(didCopyPIN ? "Copied pairing PIN" : "Copy pairing PIN")
                }
            }

            pinTilesView(signerManager.livePairingPIN)
                .frame(maxWidth: .infinity)
                .background {
                    // Inline sample buffer host keeps AVPictureInPictureController ready on demand.
                    LCSelfSignerPairingPiPHostView()
                        .frame(width: 180, height: 72)
                        .opacity(0.01)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }

            VStack(alignment: .leading, spacing: 8) {
                pairingStepRow(number: 1, text: "Tap below to float the PIN")
                pairingStepRow(number: 2, text: "Open Settings › Privacy & Security › Developer Mode")
                pairingStepRow(number: 3, text: "Tap Pair with LiveContainer & enter the floating PIN")
            }

            GlassEffectContainer(spacing: 10) {
                VStack(spacing: 10) {
                    Button {
                        toggleFloatingPIN()
                    } label: {
                        LCGlassButtonLabel(
                            title: pipController.isPiPActive ? "Hide Floating PIN" : "Float PIN Over Settings",
                            systemImage: pipController.isPiPActive ? "pip.exit" : "pip.enter",
                            prominent: true,
                            fillsWidth: true,
                            font: .headline
                        )
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.blue)
                    .controlSize(.large)

                    Button(role: .destructive) {
                        pipController.stopPiP()
                        Task { await signerManager.cancelInAppPairing() }
                    } label: {
                        Text("Cancel Pairing")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    .tint(.red)
                    .controlSize(.large)
                }
            }
        }
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    @ViewBuilder
    private func pinTilesView(_ pin: String?) -> some View {
        if let pin, !pin.isEmpty {
            let digits = Array(pin)
            if digits.count == 6 {
                HStack(spacing: 14) {
                    HStack(spacing: 6) {
                        ForEach(0..<3, id: \.self) { index in
                            pinDigitTile(String(digits[index]))
                        }
                    }
                    HStack(spacing: 6) {
                        ForEach(3..<6, id: \.self) { index in
                            pinDigitTile(String(digits[index]))
                        }
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Pairing PIN \(pin)")
            } else {
                Text(pin)
                    .font(.system(.largeTitle, design: .monospaced).weight(.bold))
                    .tracking(4)
                    .textSelection(.enabled)
                    .padding(.vertical, 8)
            }
        } else {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(signerManager.pairingStageMessage ?? "Waiting for Settings…")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
            }
            .padding(.vertical, 14)
        }
    }

    private func pinDigitTile(_ digit: String) -> some View {
        Text(digit)
            .font(.system(size: 26, weight: .bold, design: .monospaced))
            .foregroundStyle(.primary)
            .frame(width: 40, height: 50)
            .background(
                Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
    }

    private func pairingStepRow(number: Int, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)")
                .font(.caption2.monospacedDigit().weight(.bold))
                .foregroundStyle(.blue)
                .frame(width: 20, height: 20)
                .background(Color.blue.opacity(0.14), in: Circle())
                .accessibilityHidden(true)

            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Loopback & Pairing Files

    private func loopbackAndPairingFilesSection(status: LCPairingStatus) -> some View {
        Section {
            Button {
                exportLoopbackConfig()
            } label: {
                Label("Export Loopback.conf", systemImage: "square.and.arrow.up")
            }

            Button {
                isImportingPairingFile = true
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Import Pairing File")
                            .foregroundStyle(.primary)
                        Text(".rppairing / .mobiledevicepairing")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "doc.badge.plus")
                }
            }
            .disabled(signerManager.isBusy || signerManager.isPairingInProgress)

            if status.isPaired {
                Button(role: .destructive) {
                    isConfirmingRemovePairing = true
                } label: {
                    Label("Remove Pairing Files", systemImage: "trash")
                }
                .disabled(signerManager.isBusy || signerManager.isPairingInProgress)
            }
        } header: {
            Text("Loopback VPN & Pairing Files")
        } footer: {
            Text("Import Loopback.conf into the free App Store WireGuard app (works alongside SideStore.conf).")
        }
    }

    // MARK: - Zero-Computer & Shortcuts Guide

    private var automationGuideSection: some View {
        Group {
            Section("Zero-Computer Bootstrap") {
                guideOptionRow(
                    icon: "sparkles",
                    color: .blue,
                    title: "iOS 27+ On-Device Pairing",
                    detail: "Bootstrap with siboot in a-Shell mini + WireGuard Loopback, then tap Pair This Device above."
                )
                guideOptionRow(
                    icon: "doc.badge.gearshape",
                    color: .indigo,
                    title: "iOS 26.4–26.x Pairing File",
                    detail: "Import a one-time .rppairing file once, then refresh apps fully on-device."
                )
            }

            Section("Daily Shortcuts Automation") {
                shortcutStepRow(number: 1, title: "Set VPN → Connect Loopback")
                shortcutStepRow(number: 2, title: "Wait → 2 seconds")
                shortcutStepRow(
                    number: 3,
                    title: "Refresh All Apps",
                    detail: "Runs silently in the background."
                )
            }
        }
    }

    private func guideOptionRow(icon: String, color: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(color)
                .frame(width: 24)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func shortcutStepRow(number: Int, title: String, detail: String? = nil) -> some View {
        HStack(alignment: detail == nil ? .center : .top, spacing: 12) {
            Text("\(number)")
                .font(.caption.monospacedDigit().weight(.bold))
                .foregroundStyle(.blue)
                .frame(width: 24, height: 24)
                .background(Color.blue.opacity(0.14), in: Circle())
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.monospaced())
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Helpers & Actions

    private func dismissibleBanner(icon: String, color: Color, message: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(message)
                .font(.footnote)
                .foregroundStyle(color)
            Spacer(minLength: 6)
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Dismiss message")
        }
    }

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

    private func copyPIN(_ pin: String) {
        UIPasteboard.general.string = pin
        didCopyPIN = true
        signerManager.activeResultBanner = LCResultBannerPayload(
            style: .success,
            title: "Pairing PIN Copied",
            detail: "Paste or enter the 6-digit PIN in Settings › Developer Mode.",
            autoDismissAfter: .seconds(4.5)
        )
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            didCopyPIN = false
        }
    }

    private func toggleFloatingPIN() {
        errorMessage = nil
        if pipController.isPiPSupported {
            if pipController.isPiPActive {
                pipController.stopPiP()
                signerManager.activeResultBanner = LCResultBannerPayload(
                    style: .success,
                    title: "Floating PIN Hidden",
                    detail: "Tap Float PIN Over Settings to display it again.",
                    autoDismissAfter: .seconds(4.5)
                )
            } else {
                pipController.startPiP()
                signerManager.activeResultBanner = LCResultBannerPayload(
                    style: .success,
                    title: "Floating PIN Active",
                    detail: "Switch to Settings › Privacy & Security › Developer Mode › Pair with LiveContainer.",
                    autoDismissAfter: .seconds(4.5)
                )
            }
        } else {
            signerManager.activeResultBanner = LCResultBannerPayload(
                style: .success,
                title: "Ready to Pair",
                detail: "Switch to Settings › Privacy & Security › Developer Mode › Pair with LiveContainer and enter the 6-digit PIN.",
                autoDismissAfter: .seconds(4.5)
            )
        }
    }

    private func startPairing() async {
        errorMessage = nil
        do { try await signerManager.startInAppPairing() }
        catch { errorMessage = error.localizedDescription }
    }

    private func exportLoopbackConfig() {
        errorMessage = nil
        do { exportedConfig = ExportedLoopbackFile(url: try signerManager.exportLoopbackConfigFile()) }
        catch { errorMessage = error.localizedDescription }
    }

    private func handlePairingImport(_ result: Result<[URL], any Error>) {
        errorMessage = nil
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                _ = try signerManager.importPairingFile(from: url)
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
