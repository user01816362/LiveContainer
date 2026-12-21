import AppleAuth
import SwiftUI

struct LCStoreTransferRing: View {
    @ObservedObject var downloads: LCStoreDownloadController

    var body: some View {
        if downloads.stage == .downloading, downloads.transfer?.fraction != nil {
            ZStack {
                Circle().stroke(.secondary.opacity(0.2), lineWidth: 3)
                Circle().trim(from: 0, to: CGFloat(downloads.progress))
                    .stroke(Color.accentColor, style: .init(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.24), value: downloads.progress)
                Image(systemName: downloads.paused ? "play.fill" : "pause.fill").font(.caption2)
            }
            .frame(width: 24, height: 24)
            .accessibilityValue(downloads.progress.formatted(.percent))
        } else {
            ProgressView().controlSize(.small)
        }
    }
}

struct LCStoreTransferView: View {
    @ObservedObject var downloads: LCStoreDownloadController

    var body: some View {
        if let app = downloads.activeApp {
            HStack(spacing: 10) {
                AsyncImage(url: app.icon) { image in image.resizable() } placeholder: {
                    Image(systemName: "app.dashed")
                }
                .frame(width: 44, height: 44)
                .clipShape(.rect(cornerRadius: 10))
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(app.trackName).font(.headline).lineLimit(2)
                    Text(downloads.paused ? "lc.store.files.paused".loc : downloads.stage.localizationKey.loc)
                        .font(.caption).foregroundStyle(.secondary)
                    if let transfer = downloads.transfer, downloads.stage == .downloading {
                        let bytes = ByteCountFormatter.string(fromByteCount: transfer.receivedBytes, countStyle: .file)
                        let total = ByteCountFormatter.string(fromByteCount: transfer.expectedBytes, countStyle: .file)
                        Text(transfer.expectedBytes > 0 ? "\(bytes) / \(total)" : bytes)
                            .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if downloads.stage == .downloading, downloads.transfer != nil {
                    Button { downloads.togglePause() } label: {
                        if downloads.transfer?.fraction != nil {
                            LCStoreTransferRing(downloads: downloads)
                        } else {
                            Image(systemName: downloads.paused ? "play.circle" : "pause.circle").font(.title2)
                        }
                    }
                    .frame(minWidth: 40, minHeight: 44)
                    .accessibilityLabel(downloads.paused ? "lc.store.files.resume".loc : "lc.store.files.pause".loc)
                } else {
                    ProgressView()
                }
                Button(role: .destructive) { downloads.cancel() } label: {
                    Image(systemName: "xmark.circle").font(.title3).frame(width: 36, height: 44)
                }
                .accessibilityLabel("lc.store.cancel".loc)
            }
            .buttonStyle(.borderless)
            if downloads.stage == .validating {
                Text("lc.store.download.cancelAfterValidation".loc).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}
