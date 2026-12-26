//  LCInstallOnAnotherIPhoneView.swift
//  LiveContainerSwiftUI
//
//  Install on another iPhone. Apple Remote Pairing is the trust boundary:
//  the guest confirms with Apple's 6-digit PIN in Settings → Developer Mode.
//  Apple ID/password/2FA stay on this iPhone; the LAN URL/QR serves only a
//  read-only pairing instruction page with no credentials.

import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class LCInstallOnAnotherIPhone: ObservableObject {
    enum Signer { case host, guest }
    enum NetworkMode { case qr, manual }
    enum Step { case app, signer, network, pairing, approve, done }

    @Published var step: Step = .app
    @Published var signer: Signer = .host
    @Published var networkMode: NetworkMode = .qr
    @Published var source: URL?
    @Published var guestEmail = ""
    @Published var guestPassword = ""
    @Published var manualIP = ""
    @Published var manualIPError: String?
    @Published var peer: LCSelfSignerPeer?
    @Published var pin = ""
    @Published var shareURL: URL?
    @Published var pageOpened = false
    @Published var status = ""
    @Published var error: String?
    @Published var progress = 0.0
    @Published private(set) var running = false

    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var lanServer: LCRemoteInstallLanServer?
    private let manager = LCSelfSignerManager.shared

    private var hostWiFiIP: String { LCRemoteInstallEndpointValidator.ownWiFiIPv4() ?? "" }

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
        shareURL = nil
        pageOpened = false
    }

    func stop() {
        generation = UUID()
        task?.cancel()
        task = nil
        running = false
        lanServer?.stop()
        lanServer = nil
        manager.cancelPendingTwoFactor()
        guestPassword = ""
        clearSession()
    }

    private func stopPairingOnly() {
        lanServer?.stop()
        lanServer = nil
        manager.cancelPendingTwoFactor()
        clearSession()
    }

    private func clearSession() {
        pin = ""
        peer = nil
        shareURL = nil
        pageOpened = false
    }

    func prepare() {
        guard canPrepare else { return }
        let token = UUID()
        generation = token
        running = true
        error = nil
        progress = 0
        status = "Waiting for the other iPhone…"
        pageOpened = false

        if networkMode == .qr {
            let app = source?.deletingPathExtension().lastPathComponent ?? "LiveContainer"
            let server = LCRemoteInstallLanServer(appName: app)
            server.onURL = { [weak self] url in
                Task { @MainActor in self?.shareURL = url }
            }
            server.onVisit = { [weak self] in
                Task { @MainActor in self?.pageOpened = true }
            }
            lanServer = server
            if let ip = LCRemoteInstallEndpointValidator.ownWiFiIPv4() {
                server.start(lanHost: ip)
            } else {
                error = LCRemoteInstallError.serverUnavailable.localizedDescription
                running = false
                return
            }
        }

        step = .pairing
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let paired = try await pair(token)
                try Task.checkCancellation()
                if self.networkMode == .manual,
                   let manual = try? LCRemoteInstallEndpointValidator.normalizeAndValidate(self.manualIP) {
                    let verified = try await LCSelfSignerDeviceBridge.shared.queryDeviceUDID(
                        rpPairingData: paired.pairing, peerHost: manual
                    )
                    guard verified == paired.udid else {
                        throw LCRemoteInstallError.ownAddress
                    }
                    let override = LCSelfSignerPeer(
                        name: paired.name, model: paired.model, udid: paired.udid,
                        address: manual, pairing: paired.pairing
                    )
                    self.peer = override
                } else {
                    self.peer = paired
                }
                self.lanServer?.stop()
                self.lanServer = nil
                self.running = false
                self.step = .approve
            } catch {
                self.lanServer?.stop()
                self.lanServer = nil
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
    private let manager = LCSelfSignerManager.shared

    var body: some View {
        Form {
            if install.step == .app {
                Section("lc.remote.install.app".loc) {
                    Button { install.source = nil } label: {
                        HStack {
                            Label("lc.remote.install.thisLC".loc, systemImage: "square.stack.3d.up")
                            Spacer()
                            if install.source == nil { Image(systemName: "checkmark") }
                        }
                    }
                    Button { picking = true } label: {
                        Label(install.source?.lastPathComponent ?? "lc.remote.install.chooseIPA".loc,
                              systemImage: "doc.badge.plus")
                    }
                }
                .disabled(install.running)
                Section {
                    Button("lc.remote.install.next".loc) { install.resetTo(.signer) }
                        .buttonStyle(.glassProminent)
                }
            }

            if install.step == .signer {
                Section("lc.remote.install.whoSigns".loc) {
                    Picker("lc.remote.install.signedBy".loc, selection: $install.signer) {
                        Text("lc.remote.install.myAccount".loc).tag(LCInstallOnAnotherIPhone.Signer.host)
                        Text("lc.remote.install.theirAccount".loc).tag(LCInstallOnAnotherIPhone.Signer.guest)
                    }
                    if install.signer == .guest {
                        TextField("lc.remote.install.appleID".loc, text: $install.guestEmail)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never).keyboardType(.emailAddress)
                        SecureField("lc.remote.install.password".loc, text: $install.guestPassword)
                        Text("lc.remote.install.ephemeralNote".loc)
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button("lc.remote.install.back".loc) { install.resetTo(.app) }
                    Button("lc.remote.install.next".loc) { install.resetTo(.network) }
                        .buttonStyle(.glassProminent)
                }
            }

            if install.step == .network {
                Section("lc.remote.install.networkMode".loc) {
                    Picker("lc.remote.install.connection".loc, selection: $install.networkMode) {
                        Text("lc.remote.install.qrMode".loc).tag(LCInstallOnAnotherIPhone.NetworkMode.qr)
                        Text("lc.remote.install.manualMode".loc).tag(LCInstallOnAnotherIPhone.NetworkMode.manual)
                    }
                    .pickerStyle(.segmented)
                }
                if install.networkMode == .manual {
                    Section("lc.remote.install.manualIP".loc) {
                        TextField("192.168.1.42", text: $install.manualIP)
                            .textInputAutocapitalization(.never).keyboardType(.numbersAndPunctuation)
                        if let hint = LCRemoteInstallEndpointValidator.ownWiFiIPv4() {
                            Text("lc.remote.install.wifiHint %@".localizeWithFormat(hint))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if let err = install.manualIPError { Text(err).foregroundStyle(.red).font(.caption) }
                    }
                } else {
                    Section("lc.remote.install.lanInfo".loc) {
                        Text("lc.remote.install.lanExplanation".loc)
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button("lc.remote.install.back".loc) { install.resetTo(.signer) }
                    Button("lc.remote.install.prepare".loc) {
                        install.manualIPError = nil
                        do {
                            if install.networkMode == .manual {
                                _ = try LCRemoteInstallEndpointValidator.normalizeAndValidate(install.manualIP)
                            }
                            install.prepare()
                        } catch {
                            install.manualIPError = (error as? LCRemoteInstallError)?.localizedDescription
                                ?? error.localizedDescription
                        }
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(!install.canPrepare)
                }
            }

            if install.step == .pairing {
                Section("lc.remote.install.pairing".loc) {
                    if let url = install.shareURL, let image = LCRemoteInstallQRCode.image(from: url) {
                        Image(uiImage: image)
                            .interpolation(.none)
                            .resizable().scaledToFit()
                            .frame(width: 210, height: 210)
                            .background(.white, in: .rect(cornerRadius: 16))
                            .overlay(RoundedRectangle(cornerRadius: 16).stroke(.secondary.opacity(0.3)))
                            .accessibilityLabel("lc.remote.install.qrLabel".loc)
                        Text(url.absoluteString)
                            .font(.caption2.monospaced()).textSelection(.enabled)
                    }
                    if install.pageOpened {
                        Label("lc.remote.install.pageOpened".loc, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green).font(.caption)
                    }
                    Text("lc.remote.install.pairInstructions".loc)
                        .font(.footnote).foregroundStyle(.secondary)
                    if !install.pin.isEmpty {
                        Text(verbatim: install.pin)
                            .font(.largeTitle.monospacedDigit().bold())
                            .privacySensitive().frame(maxWidth: .infinity)
                    }
                    if let peer = install.peer { LabeledContent("Device", value: peer.name) }
                }
                Section {
                    if install.running { ProgressView(value: install.progress) }
                    if !install.status.isEmpty { Text(install.status).font(.caption) }
                    if let error = install.error { Text(error).foregroundStyle(.red).font(.caption) }
                    Button("lc.store.cancel".loc, role: .cancel) { install.stop() }
                }
            }

            if install.step == .approve, let peer = install.peer {
                Section("lc.remote.install.approveTitle".loc) {
                    LabeledContent("lc.remote.install.device".loc, value: peer.name)
                    LabeledContent("lc.remote.install.signer".loc, value: install.signer == .host
                                   ? (manager.activeAccount?.appleID ?? "—") : install.guestEmail)
                    LabeledContent("lc.remote.install.app".loc,
                                   value: install.source?.lastPathComponent ?? "LiveContainer")
                    Text("lc.remote.install.approveNote".loc)
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    if install.running { ProgressView(value: install.progress) }
                    if !install.status.isEmpty { Text(install.status).font(.caption) }
                    if let error = install.error { Text(error).foregroundStyle(.red).font(.caption) }
                    Button("lc.remote.install.allow".loc, systemImage: "checkmark.shield") {
                        install.approveAndInstall()
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(install.running)
                    Button("lc.remote.install.deny".loc, role: .destructive) { install.deny() }
                        .disabled(install.running)
                }
            }

            if install.step == .done {
                Section("lc.remote.install.doneTitle".loc) {
                    Text(install.status).font(.subheadline)
                    Button("lc.remote.install.startOver".loc) {
                        install.stop()
                        install.resetTo(.app)
                    }
                    .buttonStyle(.glassProminent)
                }
            }
        }
        .navigationTitle("lc.remote.install.title".loc)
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
