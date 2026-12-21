import SwiftUI

struct LCQueuedStoreInstallSection: View {
    let ipaURL: URL
    let hasAccount: Bool
    let canResume: Bool
    let isInstalling: Bool
    let onResume: () -> Void
    let onCancel: () -> Void

    var body: some View {
        Section("lc.store.decrypt.queuedInstall".loc) {
            Label(ipaURL.lastPathComponent, systemImage: "doc.text")
                .lineLimit(1)
                .truncationMode(.middle)
            if !hasAccount {
                Text("lc.store.decrypt.queuedNeedsSignIn".loc)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if isInstalling {
                Text("lc.store.decrypt.queuedInstalling".loc)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !canResume {
                Text("lc.store.decrypt.queuedNeedsDevice".loc)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("lc.store.decrypt.queuedReady".loc)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button("lc.store.decrypt.resumeDeviceInstall".loc, systemImage: "play.fill", action: onResume)
                .disabled(!hasAccount || !canResume || isInstalling)
            Button("lc.store.decrypt.cancelQueuedInstall".loc, role: .cancel, action: onCancel)
                .disabled(isInstalling)
        }
    }
}
