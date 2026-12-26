//  LCStoreDecryptView.swift
//  LiveContainerSwiftUI
//
//  Native UI for local and automatic iOS system FairPlay decryption.

import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class LCStoreDecryptController: ObservableObject {
    @Published var busy = false
    @Published var fraction: Double = 0
    @Published var stage: LCStoreDecryptStage = .extracting
    @Published var failure: LCStoreDecryptFailure?
    @Published var result: LCStoreDecryptResult?
    @Published var redact = true
    @Published var selectedIPA: URL?

    private var ownsSelectedIPA = false
    private var decryptTask: Task<Void, Never>?

    func selectIPA(_ url: URL, importedCopy: Bool) {
        guard !busy else { return }
        if ownsSelectedIPA, selectedIPA != url, let selectedIPA {
            try? FileManager.default.removeItem(at: selectedIPA)
        }
        selectedIPA = url
        ownsSelectedIPA = importedCopy
        result = nil
        failure = nil
        fraction = 0
    }

    func cleanupSelectedImport() {
        guard ownsSelectedIPA, let selectedIPA else { return }
        try? FileManager.default.removeItem(at: selectedIPA)
        self.selectedIPA = nil
        ownsSelectedIPA = false
    }

    func decrypt() {
        guard let source = selectedIPA else {
            failure = LCStoreDecryptFailure(
                title: "lc.store.decrypt.failure.genericTitle".loc,
                reason: "lc.store.decrypt.error.noIPA".loc,
                advice: nil, isCertain: true, technicalDetail: nil
            )
            return
        }
        guard !busy else { return }
        busy = true
        fraction = 0
        stage = .extracting
        failure = nil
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
                    if error is CancellationError {
                        controller.cleanupSelectedImport()
                    } else {
                        controller.failure = (error as? LCStoreDecryptLocalizedError)?.structuredFailure
                            ?? LCStoreDecryptFailure(
                                title: "lc.store.decrypt.failure.genericTitle".loc,
                                reason: error.localizedDescription,
                                advice: nil, isCertain: true, technicalDetail: nil
                            )
                    }
                    controller.busy = false
                    controller.decryptTask = nil
                }
            }
        }
    }

    func cancel() {
        decryptTask?.cancel()
    }
}

struct LCStoreDecryptView: View {
    let installDecrypted: (URL, LCStoreHubView.Destination) -> Void
    let initialIPA: URL?
    @StateObject private var controller = LCStoreDecryptController()
    @State private var showingIPAImporter = false
    @State private var environmentReport = ""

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
                Label("lc.store.decrypt.systemAccountHint".loc, systemImage: "person.crop.circle.badge.checkmark")
                    .font(.subheadline)
                Text("lc.store.decrypt.appGroupHint".loc)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                DisclosureGroup("lc.store.decrypt.environment".loc) {
                    Text(environmentReport)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle("lc.store.decrypt.redact".loc, isOn: $controller.redact)
                Text("lc.store.decrypt.redactHint".loc)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    controller.decrypt()
                } label: {
                    Label("lc.store.decrypt.action".loc, systemImage: "lock.open")
                }
                .buttonStyle(.glassProminent)
                .disabled(controller.busy || controller.selectedIPA == nil)
                if controller.busy {
                    ProgressView(value: controller.fraction)
                    Text(controller.stage.localizationKey.loc)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("lc.store.cancel".loc, role: .cancel) { controller.cancel() }
                }
            }

            if let failure = controller.failure {
                Section("lc.store.decrypt.failure.title".loc) {
                    Text(failure.title).font(.headline)
                    Text(failure.reason).font(.caption)
                    if let advice = failure.advice {
                        Text(advice).font(.caption).foregroundStyle(.secondary)
                    }
                    if !failure.isCertain {
                        Text("lc.store.decrypt.failure.uncertain".loc)
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    if let detail = failure.technicalDetail, !detail.isEmpty {
                        DisclosureGroup("lc.store.decrypt.failure.details".loc) {
                            Text(detail)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if let result = controller.result {
                Section("lc.store.decrypt.resultHeader".loc) {
                    Text(result.displayName ?? result.outputURL.lastPathComponent)
                        .font(.headline)
                    Text("lc.store.decrypt.resultDetail %@ %@".localizeWithFormat(
                        result.bundleIdentifier ?? "—", result.version ?? "—"
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
        .onAppear {
            environmentReport = LCSystemFairPlayEnvironment.describe()
            if controller.selectedIPA == nil, let initialIPA {
                controller.selectIPA(initialIPA, importedCopy: false)
            }
        }
        .onChange(of: initialIPA) { _, newValue in
            if let newValue { controller.selectIPA(newValue, importedCopy: false) }
        }
        .onDisappear {
            if controller.busy { controller.cancel() }
            else { controller.cleanupSelectedImport() }
        }
    }
}
