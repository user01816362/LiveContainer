import SwiftUI
import UniformTypeIdentifiers
import Darwin

/// Installs an app on another iPhone. The other person can sign with their own
/// Apple ID, which is kept in memory for the run and never written to the
/// keychain, or the host can sign with the account already on this iPhone.
@MainActor
final class LCInstallOnAnotherIPhone: ObservableObject {
    enum Signer { case host, guest }

    @Published var signer: Signer = .host
    @Published var source: URL?
    @Published var guestEmail = ""
    @Published var guestPassword = ""
    @Published var peer: LCSelfSignerPeer?
    @Published var pin = ""
    @Published var status = ""
    @Published var error: String?
    @Published var progress = 0.0
    @Published var shareURL: URL?
    @Published private(set) var running = false

    private var task: Task<Void, Never>?
    private var generation = UUID()
    private let manager = LCSelfSignerManager.shared

    var canRun: Bool {
        guard !running, !manager.isBusy, !manager.isPairingInProgress else { return false }
        switch signer {
        case .host: return manager.activeAccount != nil
        case .guest: return guestEmail.contains("@") && guestPassword.count >= 8
        }
    }

    func stop() {
        generation = UUID()
        task?.cancel()
        task = nil
        running = false
        peer = nil
        pin = ""
        status = ""
        shareURL = nil
    }

    func start() {
        guard canRun else { return }
        let token = UUID()
        generation = token
        running = true
        error = nil
        progress = 0
        status = "Waiting for the other iPhone…"
        task = Task { [weak self] in
            guard let self else { return }
            defer { running = false; task = nil; pin = "" }
            do {
                let paired = try await pair(token)
                try Task.checkCancellation()
                let (account, session) = try await resolveSigner()
                try Task.checkCancellation()
                let ipa = try await resolveIPA()
                let guestSession = signer == .guest ? session : nil
                let scoped = source?.startAccessingSecurityScopedResource() == true
                defer {
                    if scoped { source?.stopAccessingSecurityScopedResource() }
                    if source == nil { try? FileManager.default.removeItem(at: ipa) }
                }
                _ = try await LCSelfSignerInstallService.shared.sideloadIPA(
                    at: ipa, account: account, settings: manager.settings,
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
                status = "Installed on \(paired.name)."
                peer = nil
                guestPassword = ""
                _ = session
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
                status = ""
            }
        }
    }

    private func pair(_ token: UUID) async throws -> LCSelfSignerPeer {
        if let peer { return peer }
        let paired = try await LCSelfSignerDeviceBridge.shared.pairNearby { [weak self] code in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.pin = code
            }
        }
        peer = paired
        return paired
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
                await LCSelfSignerManager.shared.answerTwoFactor(prompt)
            }
            // Their certificate is used for this install and then discarded.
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

    /// A same-Wi-Fi page the other person opens to confirm the app. It carries
    /// no credentials. Their Apple ID is typed on this iPhone.
    func makeSharePage() -> URL? {
        let address = LCInstallWiFiAddress.current() ?? ""
        guard !address.isEmpty else { return nil }
        let app = source?.deletingPathExtension().lastPathComponent ?? "LiveContainer"
        let html = """
        <!doctype html><meta name=viewport content="width=device-width,initial-scale=1">
        <title>Install</title>
        <body style="font: -apple-system-body; padding: 32px; text-align: center">
        <h1>\(app)</h1>
        <p>This iPhone will install \(app) for you. Confirm on the other iPhone to continue.</p>
        <p>Nothing you type here is saved.</p>
        </body>
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("install.html")
        try? html.data(using: .utf8)?.write(to: url)
        shareURL = URL(string: "http://\(address)/")
        return shareURL
    }
}

enum LCInstallWiFiAddress {
    static func current() -> String? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return nil }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == AF_INET else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &buffer, socklen_t(NI_MAXHOST), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: buffer)
            if !ip.hasPrefix("127.") { return ip }
        }
        return nil
    }
}

struct LCInstallOnAnotherIPhoneView: View {
    @StateObject private var install = LCInstallOnAnotherIPhone()
    @State private var picking = false

    var body: some View {
        Form {
            Section("App") {
                Button { install.source = nil } label: {
                    HStack {
                        Label("This LiveContainer", systemImage: "square.stack.3d.up")
                        Spacer()
                        if install.source == nil { Image(systemName: "checkmark") }
                    }
                }
                Button { picking = true } label: {
                    Label(install.source?.lastPathComponent ?? "Choose an IPA", systemImage: "doc.badge.plus")
                }
            }.buttonStyle(.borderless).disabled(install.running)

            Section {
                Picker("Signed by", selection: $install.signer) {
                    Text("My Apple ID").tag(LCInstallOnAnotherIPhone.Signer.host)
                    Text("Their Apple ID").tag(LCInstallOnAnotherIPhone.Signer.guest)
                }
                if install.signer == .guest {
                    TextField("Their Apple ID", text: $install.guestEmail)
                        .textContentType(.username).textInputAutocapitalization(.never).keyboardType(.emailAddress)
                    SecureField("Password", text: $install.guestPassword)
                    Text("Used once for this install and not saved on this iPhone.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } header: { Text("Who signs") }

            Section("The other iPhone") {
                Text("Both iPhones join the same Wi-Fi. On the other one open Settings, Privacy & Security, Developer Mode, then LiveContainer Nearby, and enter the code shown here.")
                    .font(.footnote).foregroundStyle(.secondary)
                if !install.pin.isEmpty {
                    Text(verbatim: install.pin).font(.largeTitle.monospacedDigit().bold())
                        .privacySensitive().frame(maxWidth: .infinity)
                }
                if let peer = install.peer {
                    LabeledContent("Device", value: peer.name)
                }
                if let url = install.shareURL {
                    Text(url.absoluteString).font(.footnote.monospaced()).textSelection(.enabled)
                }
            }

            Section {
                if install.running { ProgressView(value: install.progress) }
                if !install.status.isEmpty { Text(install.status) }
                if let error = install.error { Text(error).foregroundStyle(.red) }
                Button("Install", systemImage: "arrow.down.app") { install.start() }
                    .disabled(!install.canRun)
                if install.running {
                    Button("Cancel", role: .cancel) { install.stop() }
                }
            }
        }
        .navigationTitle("Install on another iPhone")
        .fileImporter(isPresented: $picking, allowedContentTypes: [.ipa, .tipa]) { result in
            if case .success(let url) = result { install.source = url }
            else if case .failure(let error) = result { install.error = error.localizedDescription }
        }
        .onDisappear { if !picking { install.stop() } }
    }
}
