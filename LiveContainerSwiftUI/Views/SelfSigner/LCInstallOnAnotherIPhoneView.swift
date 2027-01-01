//  LCInstallOnAnotherIPhoneView.swift
//  LiveContainerSwiftUI
//
//  Install on another iPhone. Apple Remote Pairing is the trust boundary:
//  the guest confirms with Apple's 6-digit PIN in Settings → Developer Mode.
//  Apple ID/password/2FA stay on this iPhone. The other iPhone is reached on
//  Wi-Fi by its LAN IP, verified against the pairing UDID.

import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
final class LCInstallOnAnotherIPhone: ObservableObject {
    enum Signer { case host, guest }
    enum NetworkMode { case settings, manual }
    enum Step { case app, signer, network, pairing, approve, done }

    @Published var step: Step = .app
    @Published var signer: Signer = .host
    @Published var networkMode: NetworkMode = .settings
    @Published var source: URL?
    @Published var guestEmail = ""
    @Published var guestPassword = ""
    @Published var manualIP = ""
    @Published var manualIPError: String?
    @Published var peer: LCSelfSignerPeer?
    @Published var pin = ""
    @Published var status = ""
    @Published var error: String?
    @Published var progress = 0.0
    @Published private(set) var running = false

    private var task: Task<Void, Never>?
    private var generation = UUID()
    private let manager = LCSelfSignerManager.shared

    var manualAddressValid: Bool {
        (try? LCRemoteInstallEndpointValidator.normalizeAndValidate(manualIP)) != nil
    }

    var canPrepare: Bool {
        guard !running else { return false }
        if networkMode == .manual, !manualAddressValid { return false }
        switch signer {
        case .host: return manager.activeAccount != nil
        case .guest: return guestEmail.contains("@") && guestPassword.count >= 8
        }
    }

    func resetTo(_ target: Step) {
        guard !running else { return }
        stopPairingOnly()
        step = target
        error = nil
        status = ""
        pin = ""
        peer = nil
    }

    func stop() {
        generation = UUID()
        task?.cancel()
        task = nil
        // Cancelling the task does not unblock the pairing socket. The bridge
        // has to be told, or the screen stays on the pairing step.
        LCSelfSignerDeviceBridge.shared.cancelInAppPairing()
        running = false
        manager.cancelPendingTwoFactor()
        guestPassword = ""
        clearSession()
        error = nil
        status = ""
        if step == .pairing || step == .approve { step = .network }
    }

    private func stopPairingOnly() {
        manager.cancelPendingTwoFactor()
        clearSession()
    }

    private func clearSession() {
        pin = ""
        peer = nil
    }

    func prepare() {
        guard canPrepare else { return }
        let token = UUID()
        generation = token
        running = true
        error = nil
        progress = 0
        status = "Waiting for the other iPhone…"

        let targetIP: String?
        if networkMode == .manual {
            guard let manual = try? LCRemoteInstallEndpointValidator.normalizeAndValidate(manualIP) else {
                manualIPError = LCRemoteInstallError.invalidIPv4.localizedDescription
                running = false
                return
            }
            targetIP = manual
        } else {
            targetIP = nil
        }

        step = .pairing
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let paired = try await pair(token)
                try Task.checkCancellation()
                if let manual = targetIP {
                    let verified = try await LCSelfSignerDeviceBridge.shared.queryDeviceUDID(
                        rpPairingData: paired.pairing, peerHost: manual
                    )
                    guard verified == paired.udid else {
                        throw LCRemoteInstallError.ownAddress
                    }
                    self.peer = LCSelfSignerPeer(
                        name: paired.name, model: paired.model, udid: paired.udid,
                        address: manual, pairing: paired.pairing
                    )
                } else {
                    // The address came from the TCP connection the other iPhone
                    // made when it paired from its own Settings.
                    self.peer = paired
                }
                self.running = false
                self.step = .approve
            } catch {
                self.running = false
                guard !Task.isCancelled else { return }
                self.error = (error as? LCRemoteInstallError)?.localizedDescription
                    ?? LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
                self.status = ""
            }
        }
    }

    func approveAndInstall() {
        guard let paired = peer, !running else { return }
        let token = UUID()
        generation = token
        running = true
        error = nil
        progress = 0
        status = "Signing and installing…"
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let (account, session) = try await resolveSigner()
                try Task.checkCancellation()
                let ipa = try await resolveIPA()
                let guestSession = self.signer == .guest ? session : nil
                let scoped = self.source?.startAccessingSecurityScopedResource() == true
                defer {
                    if scoped { self.source?.stopAccessingSecurityScopedResource() }
                    if self.source == nil { try? FileManager.default.removeItem(at: ipa) }
                }
                _ = try await LCSelfSignerInstallService.shared.sideloadIPA(
                    at: ipa, account: account, settings: self.manager.settings,
                    rpPairingData: paired.pairing, cachedPort: nil,
                    deviceUDID: paired.udid, deviceName: paired.name,
                    deviceModel: paired.model, peerHost: paired.address,
                    sessionOverride: guestSession,
                    progress: { @Sendable fraction, message in
                        Task { @MainActor in
                            guard self.generation == token else { return }
                            self.progress = fraction
                            self.status = message
                        }
                    })
                try Task.checkCancellation()
                self.status = "Installed on \(paired.name)."
                self.guestPassword = ""
                self.peer = nil
                self.step = .done
                self.running = false
            } catch {
                self.running = false
                self.guestPassword = ""
                self.manager.cancelPendingTwoFactor()
                guard !Task.isCancelled else { return }
                self.error = LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
                self.status = ""
            }
        }
    }

    func deny() {
        manager.cancelPendingTwoFactor()
        peer = nil
        guestPassword = ""
        step = .signer
        status = ""
        error = nil
    }

    private func pair(_ token: UUID) async throws -> LCSelfSignerPeer {
        if let peer { return peer }
        return try await LCSelfSignerDeviceBridge.shared.pairNearby { [weak self] code in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.pin = code
            }
        }
    }

    private func resolveSigner() async throws -> (LCSignerAccountRecord, LCPortalSession) {
        switch signer {
        case .host:
            guard let account = manager.activeAccount else { throw LCSelfSignerError.notSignedIn }
            let session = try await LCSelfSignerAuthService.shared.loadValidSession(
                accountID: account.id, settings: manager.settings, appleID: account.appleID)
            return (account, session)
        case .guest:
            status = "Signing in with their Apple ID…"
            let result = try await LCSelfSignerAuthService.shared.signInGuest(
                appleID: guestEmail, password: guestPassword, settings: manager.settings
            ) { prompt in
                await self.manager.answerTwoFactor(prompt)
            }
            var account = result.account
            account.id = "guest"
            return (account, result.session)
        }
    }

    private func resolveIPA() async throws -> URL {
        if let source { return source }
        return try await Task.detached(priority: .userInitiated) {
            try LCSelfSignerInstallService.packageRunningAppBundleAsTempIPA()
        }.value
    }
}

struct LCInstallOnAnotherIPhoneView: View {
    @StateObject private var install = LCInstallOnAnotherIPhone()
    @State private var picking = false
    @State private var showTwoFactor = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private let manager = LCSelfSignerManager.shared

    private var stepIndex: Int {
        switch install.step {
        case .app: 0
        case .signer: 1
        case .network: 2
        case .pairing: 3
        case .approve: 4
        case .done: 5
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                LCInstallStepHeader(index: stepIndex)

                if install.step == .app {
                    LCInstallCard(icon: "app.badge", tint: .blue,
                                  title: "lc.remote.install.app".loc,
                                  subtitle: "lc.remote.install.appHint".loc) {
                        LCInstallChoiceRow(
                            icon: "square.stack.3d.up", title: "lc.remote.install.thisLC".loc,
                            selected: install.source == nil
                        ) { install.source = nil }
                        LCInstallChoiceRow(
                            icon: "doc.badge.plus",
                            title: install.source?.lastPathComponent ?? "lc.remote.install.chooseIPA".loc,
                            selected: install.source != nil
                        ) { picking = true }
                    }
                    LCInstallPrimaryButton("lc.remote.install.next".loc, systemImage: "arrow.right") {
                        install.resetTo(.signer)
                    }
                }

                if install.step == .signer {
                    LCInstallCard(icon: "person.crop.circle.badge.checkmark", tint: .indigo,
                                  title: "lc.remote.install.whoSigns".loc,
                                  subtitle: "lc.remote.install.whoSignsHint".loc) {
                        Picker("lc.remote.install.signedBy".loc, selection: $install.signer) {
                            Text("lc.remote.install.myAccount".loc).tag(LCInstallOnAnotherIPhone.Signer.host)
                            Text("lc.remote.install.theirAccount".loc).tag(LCInstallOnAnotherIPhone.Signer.guest)
                        }
                        .pickerStyle(.segmented)
                        if install.signer == .guest {
                            Divider()
                            TextField("lc.remote.install.appleID".loc, text: $install.guestEmail)
                                .textContentType(.username)
                                .textInputAutocapitalization(.never).keyboardType(.emailAddress)
                            SecureField("lc.remote.install.password".loc, text: $install.guestPassword)
                            Label("lc.remote.install.ephemeralNote".loc, systemImage: "lock.shield")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 12) {
                        LCInstallSecondaryButton("lc.remote.install.back".loc) { install.resetTo(.app) }
                        LCInstallPrimaryButton("lc.remote.install.next".loc, systemImage: "arrow.right") {
                            install.resetTo(.network)
                        }
                    }
                }

                if install.step == .network {
                    LCInstallCard(icon: "wifi", tint: .cyan,
                                  title: "lc.remote.install.askIP".loc,
                                  subtitle: "lc.remote.install.askIPOptional".loc) {
                        LCInstallChoiceRow(
                            icon: "network",
                            title: "lc.remote.install.askIPYes".loc,
                            detail: "lc.remote.install.askIPYesDetail".loc,
                            selected: install.networkMode == .manual
                        ) { install.networkMode = .manual }
                        LCInstallChoiceRow(
                            icon: "gearshape",
                            title: "lc.remote.install.askIPNo".loc,
                            detail: "lc.remote.install.askIPNoDetail".loc,
                            selected: install.networkMode == .settings
                        ) {
                            install.networkMode = .settings
                            install.manualIPError = nil
                        }
                        if install.networkMode == .manual {
                            Divider()
                            TextField("lc.remote.install.manualIP".loc, text: $install.manualIP)
                                .textInputAutocapitalization(.never).keyboardType(.numbersAndPunctuation)
                            if let hint = LCRemoteInstallEndpointValidator.ownWiFiIPv4() {
                                Text("lc.remote.install.wifiHint %@".localizeWithFormat(hint))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if let err = install.manualIPError {
                                Label(err, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption).foregroundStyle(.red)
                            }
                        }
                    }
                    HStack(spacing: 12) {
                        LCInstallSecondaryButton("lc.remote.install.back".loc) { install.resetTo(.signer) }
                        LCInstallPrimaryButton("lc.remote.install.next".loc, systemImage: "arrow.right") {
                            install.manualIPError = nil
                            install.prepare()
                        }
                        .disabled(!install.canPrepare)
                    }
                }

                if install.step == .pairing {
                    LCInstallCard(icon: "iphone.gen3.radiowaves.left.and.right", tint: .blue,
                                  title: "lc.remote.install.pairing".loc,
                                  subtitle: install.networkMode == .settings
                                      ? "lc.remote.install.pairInstructions".loc
                                      : "lc.remote.install.networkHint".loc) {
                        if !install.pin.isEmpty {
                            LCInstallPairingDigits(code: install.pin)
                        }
                    }
                    LCInstallStatusView(status: install.status, error: install.error,
                                        progress: install.running ? install.progress : nil)
                    LCInstallSecondaryButton("lc.store.cancel".loc, role: .destructive) {
                        install.stop()
                    }
                }

                if install.step == .approve, let peer = install.peer {
                    LCInstallCard(icon: "checkmark.shield.fill", tint: .green,
                                  title: "lc.remote.install.approveTitle".loc,
                                  subtitle: "lc.remote.install.approveNote".loc) {
                        LCInstallInfoRow(icon: "iphone.gen3", label: "lc.remote.install.device".loc,
                                         value: peer.name)
                        LCInstallInfoRow(icon: "person.crop.circle", label: "lc.remote.install.signer".loc,
                                         value: install.signer == .host
                                            ? (manager.activeAccount?.appleID ?? "—") : install.guestEmail)
                        LCInstallInfoRow(icon: "app.badge", label: "lc.remote.install.app".loc,
                                         value: install.source?.lastPathComponent ?? "LiveContainer")
                    }
                    LCInstallStatusView(status: install.status, error: install.error,
                                        progress: install.running ? install.progress : nil)
                    VStack(spacing: 12) {
                        LCInstallPrimaryButton("lc.remote.install.allow".loc,
                                               systemImage: "checkmark.shield") {
                            install.approveAndInstall()
                        }
                        .disabled(install.running)
                        LCInstallSecondaryButton("lc.remote.install.deny".loc, role: .destructive) {
                            install.deny()
                        }
                        .disabled(install.running)
                    }
                }

                if install.step == .done {
                    LCInstallCard(icon: "checkmark.circle.fill", tint: .green,
                                  title: "lc.remote.install.doneTitle".loc,
                                  subtitle: install.status) {
                        EmptyView()
                    }
                    LCInstallPrimaryButton("lc.remote.install.startOver".loc,
                                           systemImage: "arrow.counterclockwise") {
                        install.stop()
                        install.resetTo(.app)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 20)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("lc.remote.install.title".loc)
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(install.running)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.ipa, .tipa]) { result in
            if case .success(let url) = result { install.source = url }
            else if case .failure(let error) = result { install.error = error.localizedDescription }
        }
        .sheet(isPresented: $showTwoFactor) {
            LCSelfSignerSignInSheet()
        }
        .onChange(of: manager.pendingTwoFactorPrompt) { _, prompt in
            if prompt != nil { showTwoFactor = true }
        }
        .onDisappear { if !picking { install.stop() } }
    }
}

// MARK: - Adaptive UI Components

private struct LCInstallStepHeader: View {
    let index: Int
    private let steps = ["1", "2", "3", "4", "5"]

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(steps.enumerated()), id: \.offset) { position, label in
                let done = position < index
                let current = position == index
                Text(label)
                    .font(.caption.weight(.bold))
                    .frame(width: 26, height: 26)
                    .background(
                        Circle().fill(current ? Color.accentColor : (done ? Color.green : Color.secondary.opacity(0.15)))
                    )
                    .foregroundStyle(current || done ? .white : .secondary)
                    .glassEffect(.regular, in: .circle)
                    .accessibilityHidden(true)
            }
            Spacer()
        }
        .padding(.bottom, 4)
    }
}

private struct LCInstallCard<Content: View>: View {
    let icon: String
    let tint: Color
    let title: String
    let subtitle: String
    @ViewBuilder let content: Content

    init(icon: String, tint: Color, title: String, subtitle: String,
         @ViewBuilder content: () -> Content) {
        self.icon = icon
        self.tint = tint
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(tint)
                    .frame(width: 34, height: 34)
                    .background(tint.opacity(0.14), in: .rect(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }
}

private struct LCInstallChoiceRow: View {
    let icon: String
    let title: String
    var detail: String? = nil
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon).foregroundStyle(.secondary)
                    .frame(width: 22).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.semibold))
                    if let detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
                if selected {
                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct LCInstallInfoRow: View {
    let icon: String
    let label: String
    let value: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 22)
                .accessibilityHidden(true)
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).lineLimit(1).foregroundStyle(.primary)
        }
        .font(.subheadline)
    }
}

private struct LCInstallPairingDigits: View {
    let code: String

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(code.prefix(6)), id: \.self) { digit in
                Text(String(digit))
                    .font(.title.weight(.bold).monospacedDigit())
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(Color.primary.opacity(0.06), in: .rect(cornerRadius: 10))
            }
        }
        .privacySensitive()
        .accessibilityLabel("Pairing code: \(code)")
    }
}

private struct LCInstallStatusView: View {
    let status: String
    let error: String?
    let progress: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let progress {
                ProgressView(value: progress)
            }
            if !status.isEmpty {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
            }
        }
    }
}

private struct LCInstallPrimaryButton: View {
    let title: String
    var systemImage: String? = nil
    let action: () -> Void

    init(_ title: String, systemImage: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let systemImage {
                    Image(systemName: systemImage).accessibilityHidden(true)
                }
                Text(title).fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.glassProminent)
        .tint(.accentColor)
    }
}

private struct LCInstallSecondaryButton: View {
    let title: String
    var role: ButtonRole? = nil
    let action: () -> Void

    init(_ title: String, role: ButtonRole? = nil, action: @escaping () -> Void) {
        self.title = title
        self.role = role
        self.action = action
    }

    var body: some View {
        Button(role: role, action: action) {
            Text(title).frame(maxWidth: .infinity, minHeight: 42)
        }
        .buttonStyle(.glass)
    }
}
