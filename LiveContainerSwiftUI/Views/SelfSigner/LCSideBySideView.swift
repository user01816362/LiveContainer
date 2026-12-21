import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class LCNearbyInstall: ObservableObject {
    @Published var peer: LCSelfSignerPeer?
    @Published var pin = ""
    @Published var status = ""
    @Published var error: String?
    @Published var progress = 0.0
    @Published var task: Task<Void, Never>?
    private let manager = LCSelfSignerManager.shared
    private var generation = UUID()

    func stop() {
        generation = UUID()
        task?.cancel()
        peer = nil
        pin = ""
        status = ""
        error = nil
    }

    func start(source: URL?) {
        guard task == nil, !manager.isBusy, !manager.isPairingInProgress,
              !manager.isSecondaryLiveContainer, let account = manager.activeAccount else { return }
        let token = UUID()
        generation = token
        error = nil
        progress = 0
        let destination = peer
        status = destination == nil ? "lc.nearby.waiting".loc : "lc.nearby.preparing".loc
        manager.beginBusy(status, progress: 0)
        task = Task {
            defer {
                pin = ""
                manager.endBusy()
                task = nil
            }
            do {
                guard let destination else {
                    let paired = try await LCSelfSignerDeviceBridge.shared.pairNearby { [weak self] code in
                        Task { @MainActor [weak self] in
                            guard let self, self.generation == token, self.task != nil else { return }
                            self.pin = code
                        }
                    }
                    try Task.checkCancellation()
                    peer = paired
                    status = ""
                    return
                }
                let accessed = source?.startAccessingSecurityScopedResource() == true
                defer { if accessed { source?.stopAccessingSecurityScopedResource() } }
                let ipa: URL
                if let source { ipa = source }
                else {
                    ipa = try await Task.detached(priority: .userInitiated) {
                        try LCSelfSignerInstallService.packageRunningAppBundleAsTempIPA()
                    }.value
                }
                defer { if source == nil { try? FileManager.default.removeItem(at: ipa) } }
                try Task.checkCancellation()
                let result = try await LCSelfSignerInstallService.shared.sideloadIPA(
                    at: ipa, account: account, settings: manager.settings,
                    rpPairingData: destination.pairing, cachedPort: nil,
                    deviceUDID: destination.udid, deviceName: destination.name,
                    deviceModel: destination.model, peerHost: destination.address,
                    progress: { [weak self] fraction, message in
                        Task { @MainActor [weak self] in
                            guard let self, self.generation == token, self.task != nil else { return }
                            self.progress = fraction
                            self.status = message
                            self.manager.updateBusy(message, progress: fraction)
                        }
                    })
                try Task.checkCancellation()
                status = String.localizedStringWithFormat("lc.nearby.done %@ %@".loc, result.record.displayName, destination.name)
                peer = nil
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
                status = ""
            }
        }
    }
}

struct LCSideBySideView: View {
    @StateObject private var session = LCNearbyInstall()
    @State private var source: URL?
    @State private var picking = false
    private let manager = LCSelfSignerManager.shared

    var body: some View {
        Form {
            if let account = manager.activeAccount {
                Section("lc.nearby.app".loc) {
                    Button { source = nil } label: {
                        HStack {
                            Label("lc.nearby.build".loc, systemImage: "square.stack.3d.up")
                            Spacer()
                            if source == nil { Image(systemName: "checkmark") }
                        }
                    }
                    Button { picking = true } label: {
                        Label(source?.lastPathComponent ?? "lc.nearby.choose".loc, systemImage: "doc.badge.plus")
                    }
                }.buttonStyle(.borderless).disabled(session.task != nil)
                Section {
                    if let peer = session.peer {
                        LabeledContent("lc.nearby.device".loc, value: peer.name)
                        LabeledContent("lc.nearby.id".loc, value: "…\(peer.udid.suffix(6))")
                    } else {
                        Text("lc.nearby.instructions".loc)
                        if !session.pin.isEmpty {
                            Text(verbatim: session.pin).font(.largeTitle.monospacedDigit().bold())
                                .privacySensitive().frame(maxWidth: .infinity)
                        }
                    }
                    LabeledContent("lc.nearby.team".loc, value: account.selectedTeam?.name ?? account.selectedTeamID)
                } header: { Text("lc.nearby.destination".loc) } footer: {
                    Text("lc.nearby.privacy".loc)
                }
                Section {
                    if session.task != nil {
                        if session.peer == nil { ProgressView() }
                        else { ProgressView(value: session.progress) }
                    }
                    if !session.status.isEmpty { Text(session.status) }
                    if let error = session.error { Text(error).foregroundStyle(.red) }
                    if session.task == nil {
                        Button(session.peer == nil ? "lc.nearby.pair".loc : "lc.nearby.install".loc, systemImage: session.peer == nil ? "iphone.gen3.radiowaves.left.and.right" : "arrow.down.app") {
                            session.start(source: source)
                        }.buttonStyle(.borderless).disabled(manager.isBusy || manager.isPairingInProgress)
                    }
                    if (session.peer == nil) != (session.task == nil) {
                        Button(session.task == nil ? "lc.nearby.disconnect".loc : "lc.nearby.cancel".loc, role: .cancel) { session.stop() }
                            .buttonStyle(.borderless)

                    }
                }
            } else {
                Button("lc.nearby.signIn".loc) { manager.isSignInSheetPresented = true }
            }
        }
        .navigationTitle("lc.nearby.title".loc)
        .interactiveDismissDisabled(session.peer != nil && session.task != nil)
        .navigationBarBackButtonHidden(session.peer != nil && session.task != nil)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.ipa, .tipa]) { result in
            switch result {
            case .success(let url): source = url
            case .failure(let error): session.error = error.localizedDescription
            }
        }
        .onDisappear { if !picking { session.stop() } }
    }
}
