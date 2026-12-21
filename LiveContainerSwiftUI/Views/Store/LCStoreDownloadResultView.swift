import SwiftUI

struct LCStoreDownloadResultView: View {
    let result: LCStoreDownloadResult
    let installDecrypted: (URL, LCStoreHubView.Destination) -> Void
    let openDecrypt: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("lc.store.download.app".loc, value: result.appName)
                    LabeledContent("lc.store.download.bundle".loc, value: result.bundleIdentifier)
                    LabeledContent("lc.store.download.requestCountry".loc) {
                        Text("\(LCStoreRegionPicker.flag(result.requestCountryCode)) \(LCStoreRegionPicker.name(result.requestCountryCode))")
                    }
                    LabeledContent("lc.store.download.size".loc, value: ByteCountFormatter.string(fromByteCount: Int64(clamping: result.byteCount), countStyle: .file))
                }

                Section {
                    LabeledContent("lc.store.download.encryptedIPA".loc, value: result.encryptedIPA.lastPathComponent)
                    switch result.decryption {
                    case let .decrypted(url, bundle, version):
                        Label("lc.store.download.decrypted".loc, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        LabeledContent("lc.store.download.bundle".loc, value: bundle ?? result.bundleIdentifier)
                        if let version {
                            LabeledContent("lc.store.download.version".loc, value: version)
                        }
                        ShareLink(item: url) {
                            Label("lc.store.download.shareDecrypted".loc, systemImage: "square.and.arrow.up")
                        }
                        Button("lc.store.decrypt.installGuest".loc, systemImage: "square.stack.3d.up") {
                            installDecrypted(url, .guest)
                            dismiss()
                        }
                        Button("lc.store.decrypt.installDevice".loc, systemImage: "iphone") {
                            installDecrypted(url, .device)
                            dismiss()
                        }
                    case .missingCredential:
                        Text("lc.store.download.needsCredential".loc)
                            .foregroundStyle(.secondary)
                        Button("lc.store.download.openDecrypt".loc, systemImage: "lock.open") {
                            openDecrypt(result.encryptedIPA)
                            dismiss()
                        }
                    case .credentialMismatch:
                        Text("lc.store.download.credentialMismatch".loc)
                            .foregroundStyle(.secondary)
                        Button("lc.store.download.openDecrypt".loc, systemImage: "lock.open") {
                            openDecrypt(result.encryptedIPA)
                            dismiss()
                        }
                    case .cancelled:
                        Text("lc.store.download.decryptCancelled".loc)
                            .foregroundStyle(.secondary)
                        Button("lc.store.download.openDecrypt".loc, systemImage: "lock.open") {
                            openDecrypt(result.encryptedIPA)
                            dismiss()
                        }
                    case .failed(let message):
                        Text("lc.store.download.decryptFailed %@".localizeWithFormat(
                            message.hasPrefix("lc.store.") ? message.loc : message
                        ))
                            .foregroundStyle(.secondary)
                        Button("lc.store.download.openDecrypt".loc, systemImage: "lock.open") {
                            openDecrypt(result.encryptedIPA)
                            dismiss()
                        }
                    }
                } footer: {
                    Text("lc.store.download.preservedOriginal".loc)
                }
            }
            .navigationTitle("lc.store.download.result".loc)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("lc.common.done".loc) { dismiss() }
                }
            }
        }
    }
}
