//  LCStoreDecryptView.swift
//  LiveContainerSwiftUI
//
//  File-based FairPlay decryption UI. A 16-byte credential must already be
//  imported; the separate Store download flow cannot mint it.

import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class LCStoreDecryptController: ObservableObject {
    @Published var busy = false
    @Published var fraction: Double = 0
    @Published var stage: LCStoreDecryptStage = .extracting
    @Published var errorText: String?
    @Published var result: LCStoreDecryptResult?
    @Published var redact = true
    @Published var selectedIPA: URL?
    @Published var credentialText = ""
    @Published var showsCredential = false
    @Published var credentialStored = false

    private var ownsSelectedIPA = false
    private var decryptTask: Task<Void, Never>?

    func refreshCredential() {
        credentialStored = LCStoreCredentialStore.hasCredential()
        if !credentialStored { credentialText = "" }
    }

    func selectIPA(_ url: URL, importedCopy: Bool) {
        guard !busy else { return }
        if ownsSelectedIPA, selectedIPA != url, let selectedIPA {
            try? FileManager.default.removeItem(at: selectedIPA)
        }
        selectedIPA = url
        ownsSelectedIPA = importedCopy
        result = nil
        errorText = nil
    }

    func cleanupSelectedImport() {
        guard ownsSelectedIPA, let selectedIPA else { return }
        try? FileManager.default.removeItem(at: selectedIPA)
        self.selectedIPA = nil
        ownsSelectedIPA = false
    }

    func saveCredentialFromText() {
        do {
            let value = try LCStoreCredentialStore.parse(credentialText)
            _ = try LCStoreCredentialStore.save(value)
            credentialStored = true
            credentialText = ""
            showsCredential = false
            errorText = nil
        } catch {
            errorText = localized(error)
        }
    }

    func saveCredentialFromFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard (attributes[.size] as? NSNumber)?.intValue == 16 else {
                throw LCStoreCredentialError.invalidFormat
            }
            let data = try Data(contentsOf: url)
            _ = try LCStoreCredentialStore.save(data)
            credentialStored = true
            credentialText = ""
            showsCredential = false
            errorText = nil
        } catch {
            errorText = localized(error)
        }
    }

    func removeCredential() {
        do {
            try LCStoreCredentialStore.delete()
            refreshCredential()
            errorText = nil
        } catch {
            errorText = localized(error)
        }
    }

    func decrypt() {
        guard let source = selectedIPA else {
            errorText = "lc.store.decrypt.error.noIPA".loc
            return
        }
        let credentials = LCStoreCredentialStore.credentials()
        guard !credentials.isEmpty else {
            errorText = "lc.store.decrypt.error.credential".loc
            return
        }
        busy = true
        fraction = 0
        stage = .extracting
        errorText = nil
        result = nil

        let output = LCStoreDecryptService.outputURL(
            for: source,
            in: LCPath.docPath.appendingPathComponent("Decrypted", isDirectory: true)
        )
        let options = LCStoreDecryptOptions(redactAccountData: redact)
        let controller = self
        decryptTask = Task.detached(priority: .userInitiated) {
            do {
                let scoped = source.startAccessingSecurityScopedResource()
                defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                let value = try await LCStoreDecryptService.decrypt(
                    source: source,
                    destination: output,
                    credentials: credentials,
                    options: options
                ) { fraction, stage in
                    Task { @MainActor in
                        controller.fraction = fraction
                        controller.stage = stage
                    }
                }
                await MainActor.run {
                    controller.result = value
                    controller.busy = false
                    controller.decryptTask = nil
                    controller.cleanupSelectedImport()
                }
            } catch {
                await MainActor.run {
                    controller.errorText = error is CancellationError ? nil : controller.localized(error)
                    controller.busy = false
                    controller.decryptTask = nil
                    if error is CancellationError { controller.cleanupSelectedImport() }
                }
            }
        }
    }

    func cancel() {
        decryptTask?.cancel()
    }

    private func localized(_ error: Error) -> String {
        if let failure = error as? LCFairPlayError { return failure.localizationKey.loc }
        if let failure = error as? LCStoreCredentialError { return failure.localizationKey.loc }
        return error.localizedDescription
    }
}

struct LCStoreDecryptView: View {
    let installDecrypted: (URL, LCStoreHubView.Destination) -> Void
    let initialIPA: URL?
    @StateObject private var controller = LCStoreDecryptController()
    @State private var showingIPAImporter = false
    @State private var showingCredentialImporter = false

    var body: some View {
        Group {
            Section {
                Button("lc.store.decrypt.selectIPA".loc, systemImage: "doc.badge.plus") {
                    showingIPAImporter = true
                }
                .disabled(controller.busy)
                if let selected = controller.selectedIPA {
                    Text("lc.store.decrypt.selected %@".localizeWithFormat(selected.lastPathComponent))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("lc.store.decrypt.title".loc)
            } footer: {
                Text("lc.store.decrypt.footer".loc)
            }

            Section {
                if controller.credentialStored {
                    HStack {
                        Text("lc.store.decrypt.credentialStored".loc).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            .accessibilityHidden(true)
                    }
                    .accessibilityLabel("lc.store.decrypt.credentialStored".loc)
                }
                Group {
                    if controller.showsCredential {
                        TextField("lc.store.decrypt.credentialPlaceholder".loc, text: $controller.credentialText)
                    } else {
                        SecureField("lc.store.decrypt.credentialPlaceholder".loc, text: $controller.credentialText)
                    }
                }
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .keyboardType(.asciiCapable)
                Button("lc.store.decrypt.saveCredential".loc) { controller.saveCredentialFromText() }
                    .disabled(controller.busy || controller.credentialText.isEmpty)
                Button("lc.store.decrypt.importCredentialFile".loc, systemImage: "square.and.arrow.down") {
                    showingCredentialImporter = true
                }
                .disabled(controller.busy)
                if controller.credentialStored {
                    Button("lc.store.decrypt.removeCredential".loc, role: .destructive) {
                        controller.removeCredential()
                    }
                    .disabled(controller.busy)
                }
            } header: {
                Text("lc.store.decrypt.credentialHeader".loc)
            } footer: {
                Text("lc.store.decrypt.credentialFooter".loc)
            }

            Section {
                Toggle("lc.store.decrypt.redact".loc, isOn: $controller.redact)
                Text("lc.store.decrypt.redactHint".loc)
                    .font(.caption).foregroundStyle(.secondary)
                Button {
                    controller.decrypt()
                } label: {
                    Label("lc.store.decrypt.action".loc, systemImage: "lock.open")
                }
                .buttonStyle(.glassProminent)
                .disabled(controller.busy || controller.selectedIPA == nil || !controller.credentialStored)
                if controller.busy {
                    ProgressView(value: controller.fraction)
                    Text(controller.stage.localizationKey.loc)
                        .font(.caption).foregroundStyle(.secondary)
                    Button("lc.store.cancel".loc, role: .cancel) { controller.cancel() }
                }
                if let error = controller.errorText {
                    Text(error).foregroundStyle(.red).font(.caption)
                }
            }

            if let result = controller.result {
                Section("lc.store.decrypt.resultHeader".loc) {
                    Text(result.displayName ?? result.outputURL.lastPathComponent)
                        .font(.headline)
                    Text("lc.store.decrypt.resultDetail %@ %@".localizeWithFormat(
                        result.bundleIdentifier ?? "—", result.version ?? "—"
                    ))
                    .font(.caption).foregroundStyle(.secondary)
                    ShareLink(item: result.outputURL) {
                        Label("lc.store.download.shareDecrypted".loc, systemImage: "square.and.arrow.up")
                    }
                    Button("lc.store.decrypt.installGuest".loc, systemImage: "square.stack.3d.up") {
                        installDecrypted(result.outputURL, .guest)
                    }
                    Button("lc.store.decrypt.installDevice".loc, systemImage: "iphone") {
                        installDecrypted(result.outputURL, .device)
                    }
                    Button("lc.store.decrypt.clear".loc, role: .cancel) {
                        controller.result = nil
                    }
                }
            }
        }
        .betterFileImporter(isPresented: $showingIPAImporter, types: [.ipa, .tipa], multiple: false) { urls in
            guard let first = urls.first else { return }
            controller.selectIPA(first, importedCopy: true)
        } onDismiss: {
            showingIPAImporter = false
        }
        .betterFileImporter(
            isPresented: $showingCredentialImporter,
            types: [UTType(filenameExtension: "bin") ?? .data],
            multiple: false
        ) { urls in
            guard let first = urls.first else { return }
            controller.saveCredentialFromFile(first)
        } onDismiss: {
            showingCredentialImporter = false
        }
        .onAppear {
            controller.refreshCredential()
            if controller.selectedIPA == nil, let initialIPA {
                controller.selectIPA(initialIPA, importedCopy: false)
            }
        }
        .onDisappear {
            if controller.busy { controller.cancel() }
            else { controller.cleanupSelectedImport() }
        }
    }
}
