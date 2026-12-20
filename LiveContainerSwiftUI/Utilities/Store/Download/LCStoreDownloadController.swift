import Foundation
import AppleAuth

@MainActor
final class LCStoreDownloadController: ObservableObject {
    @Published private(set) var isDownloading = false
    @Published private(set) var progress = 0.0
    @Published private(set) var stage: LCStoreDownloadStage = .downloading
    @Published private(set) var errorText: String?
    @Published var result: LCStoreDownloadResult?

    private var downloadTask: Task<Void, Never>?

    func start(
        app: LCStoreCatalog.App,
        account: LCStoreAccountSession,
        acquireFreeLicense: Bool
    ) {
        guard !isDownloading else { return }
        isDownloading = true
        progress = 0
        stage = .downloading
        errorText = nil
        result = nil

        downloadTask = Task { [weak self] in
            guard let controller = self else { return }
            do {
                controller.result = try await LCStoreNativeDownloadService.download(
                    appID: app.trackId,
                    expectedBundle: app.bundleId,
                    appName: app.trackName,
                    account: account,
                    acquireFreeLicense: acquireFreeLicense,
                    onProgress: { [weak self] transfer in
                        Task { @MainActor in
                            if let fraction = transfer.fraction { self?.progress = fraction }
                        }
                    },
                    onStage: { [weak self] stage in
                        Task { @MainActor in self?.stage = stage }
                    }
                )
                controller.progress = 1
            } catch is CancellationError {
                controller.errorText = nil
            } catch {
                controller.errorText = error.localizedDescription
            }
            controller.isDownloading = false
            controller.downloadTask = nil
        }
    }

    func cancel() {
        downloadTask?.cancel()
    }
}
