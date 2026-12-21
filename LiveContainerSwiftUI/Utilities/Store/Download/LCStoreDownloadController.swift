import Foundation
import AppleAuth

@MainActor
final class LCStoreDownloadController: ObservableObject {
    @Published private(set) var isDownloading = false
    @Published private(set) var progress = 0.0
    @Published private(set) var stage: LCStoreDownloadStage = .downloading
    @Published private(set) var errorText: String?
    @Published var result: LCStoreDownloadResult?

    static let shared = LCStoreDownloadController()
    @Published private(set) var activeApp: LCStoreCatalog.App?
    @Published private(set) var paused = false
    @Published private(set) var transfer: NativeDownloadTransferProgress?
    private var tracker: NativeDownloadTransfer?

    func togglePause() {
        guard stage == .downloading, tracker?.setPaused(!paused) == true else { return }
        paused.toggle()
    }

    private var downloadTask: Task<Void, Never>?

    func start(
        app: LCStoreCatalog.App,
        account: LCStoreAccountSession
    ) {
        guard !isDownloading else { return }
        let handle = NativeDownloadTransfer()
        tracker = handle
        activeApp = app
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
                    tracker: handle,
                    onProgress: { [weak self] transfer in
                        Task { @MainActor in
                            guard let self, self.tracker === handle, self.stage == .downloading else { return }
                            self.transfer = transfer
                            self.progress = transfer.fraction ?? 0
                        }
                    },
                    onStage: { [weak self] stage in
                        Task { @MainActor in
                            guard let self, self.tracker === handle else { return }
                            self.stage = stage
                        }
                    }
                )
                controller.progress = 1
            } catch is CancellationError {
                controller.errorText = nil
            } catch {
                if Task.isCancelled {
                    controller.errorText = nil
                } else if let downloadError = error as? LCStoreDownloadError {
                    controller.errorText = downloadError.localizedMessage
                } else {
                    controller.errorText = error.localizedDescription
                }
            }
            controller.tracker = nil
            controller.activeApp = nil
            controller.transfer = nil
            controller.paused = false
            controller.isDownloading = false
            controller.downloadTask = nil
        }
    }

    func cancel() {
        downloadTask?.cancel()
    }
}
