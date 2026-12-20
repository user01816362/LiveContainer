//
//  LCDownloadManager.swift
//  LiveContainerSwiftUI
//
//  Persistent background download queue manager and local IPA install coordinator.
//

import Combine
import Foundation
import SwiftUI
import UIKit
import UserNotifications

public final class LCDownloadManager: NSObject, ObservableObject, @unchecked Sendable {
    public static let shared = LCDownloadManager()
    static let sessionIdentifier = "com.kdt.livecontainer.downloads"

    @MainActor @Published public internal(set) var items: [LCDownloadTaskItem] = []
    @MainActor @Published public var isQueueSheetPresented = false
    @MainActor @Published public var isPillDismissed = false
    @MainActor @Published public var alertTitle: String = "lc.common.error".loc
    @MainActor @Published public var alertMessage: String? = nil
    @MainActor @Published var pendingPreInstallRequest: LCPendingDownloadPreInstallRequest? = nil

    public let progressStore = LCDownloadProgressStore()
    let progressSubject = PassthroughSubject<(UUID, Double), Never>()

    @MainActor var pendingPreInstallQueue: [LCPendingDownloadPreInstallRequest] = []
    @MainActor private var pillAutoDismissTask: Task<Void, Never>?
    @MainActor var bgCompletionHandler: (() -> Void)?
    @MainActor private var hasHydratedItems = false
    @MainActor private var didCheckNotificationAuth = false
    @MainActor var latestByteCounts: [UUID: (received: Int64, total: Int64)] = [:]

    struct ThroughputSample {
        var timestamp: CFAbsoluteTime
        var totalBytes: Int64
        var ewmaBytesPerSecond: Double
    }

    let lock = NSLock()
    let persistSerialQueue = DispatchQueue(label: "com.kdt.livecontainer.downloads.persist", qos: .utility)
    var backgroundSession: URLSession!
    private var preloadedItemsSnapshot: [LCDownloadTaskItem] = []
    var taskIdToItemId: [Int: UUID] = [:]
    var resumeDataByItemId: [UUID: Data] = [:]
    var lastProgressPublish: [UUID: CFAbsoluteTime] = [:]
    var throughputByItemId: [UUID: ThroughputSample] = [:]
    var pendingBackgroundDeliveries = 0
    var didReceiveBackgroundEventsFinish = false
    var inFlightDeliveryItemIds: Set<UUID> = []

    private override init() {
        super.init()

        var preloadedItems: [LCDownloadTaskItem] = []
        if let data = try? Data(contentsOf: Self.metadataFileURL),
           let decoded = try? JSONDecoder().decode([LCDownloadTaskItem].self, from: data) {
            preloadedItems = decoded
            lock.withLock {
                self.preloadedItemsSnapshot = decoded
                for item in decoded {
                    if let tid = item.taskIdentifier {
                        taskIdToItemId[tid] = item.id
                    }
                }
            }
        }

        // Hydrate `items` synchronously before creating URLSession so cold background-wake
        // deliveries (`didFinishDownloadingTo:`) always find their persisted task records.
        if Thread.isMainThread {
            let initialItems = preloadedItems
            MainActor.assumeIsolated {
                self.items = initialItems
                self.hasHydratedItems = true
                self.seedProgressStore(from: initialItems)
                self.dismissPillIfOnlyCompleted(in: initialItems)
            }
        }

        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        if let appGroupID = LCSharedUtils.appGroupID(), !appGroupID.isEmpty, appGroupID != "Unknown" {
            config.sharedContainerIdentifier = appGroupID
        }
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = 4

        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.name = "com.kdt.livecontainer.downloads.delegate"
        self.backgroundSession = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)

        Task { @MainActor in
            self.ensureItemsHydrated()
            self.reconnectBackgroundSessionTasks()
        }
    }

    public func progressPublisher(for itemId: UUID) -> AnyPublisher<Double, Never> {
        progressSubject
            .filter { $0.0 == itemId }
            .map(\.1)
            .eraseToAnyPublisher()
    }

    @MainActor
    func ensureItemsHydrated() {
        guard !hasHydratedItems else { return }
        let snapshot = lock.withLock { preloadedItemsSnapshot }
        items = snapshot
        hasHydratedItems = true
        seedProgressStore(from: snapshot)
        dismissPillIfOnlyCompleted(in: snapshot)
    }

    @MainActor
    private var hasActiveOrPausedItems: Bool {
        items.contains { $0.state.isActive || $0.state == .paused }
            || pendingPreInstallRequest != nil
            || !pendingPreInstallQueue.isEmpty
    }

    @MainActor
    private func dismissPillIfOnlyCompleted(in list: [LCDownloadTaskItem]) {
        guard !list.isEmpty else { return }
        let hasActivePausedOrFailed = list.contains {
            $0.state.isActive || $0.state == .paused || $0.state.failedMessage != nil
        }
        if !hasActivePausedOrFailed {
            isPillDismissed = true
        }
    }

    @MainActor
    private func cancelPillAutoDismiss() {
        pillAutoDismissTask?.cancel()
        pillAutoDismissTask = nil
    }

    @MainActor
    func scheduleCompletedPillAutoDismissIfIdle() {
        cancelPillAutoDismiss()
        guard !hasActiveOrPausedItems else { return }
        pillAutoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4.5))
            guard !Task.isCancelled, let self else { return }
            guard !self.hasActiveOrPausedItems else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                self.isPillDismissed = true
            }
            self.pillAutoDismissTask = nil
        }
    }

    @MainActor
    public func dismissPill(clearingCompletedOnly: Bool = true) {
        cancelPillAutoDismiss()
        withAnimation(.easeInOut(duration: 0.25)) {
            isPillDismissed = true
        }
        guard clearingCompletedOnly else { return }
        let completedIds = items.filter { $0.state == .completed }.map(\.id)
        guard !completedIds.isEmpty else { return }
        for id in completedIds {
            removePersistedResumeData(for: id)
            latestByteCounts.removeValue(forKey: id)
            progressStore.clear(id: id)
        }
        items.removeAll { $0.state == .completed }
        persistQueue()
    }

    @MainActor
    private func seedProgressStore(from list: [LCDownloadTaskItem]) {
        for item in list {
            latestByteCounts[item.id] = (item.receivedBytes, item.totalBytes)
            let detail = Self.formatByteProgress(received: item.receivedBytes, total: item.totalBytes)
            progressStore.update(id: item.id, progress: item.progress, detail: detail, speedText: "")
        }
    }

    @MainActor
    public var activeCount: Int {
        items.filter { $0.state.isActive }.count
    }

    @MainActor
    public var hasUnfinishedOrRecentItems: Bool {
        !items.isEmpty
    }

    @MainActor
    public func activeTask(forTargetId targetId: String) -> LCDownloadTaskItem? {
        items.first { item in
            guard item.state.isActive else { return false }
            return item.targetBundleId == targetId
        }
    }

    @MainActor
    public func activeTask(forBundleId bundleId: String) -> LCDownloadTaskItem? {
        activeTask(forTargetId: bundleId)
    }

    @MainActor
    public func activeTask(forURL url: URL) -> LCDownloadTaskItem? {
        items.first { $0.url == url && ($0.state.isActive || $0.state == .paused) }
    }

    @MainActor
    func showAlert(title: String, message: String) {
        alertTitle = title
        alertMessage = message
    }

    @MainActor
    private func requestNotificationPermissionLazilyIfNeeded() {
        guard !didCheckNotificationAuth else { return }
        didCheckNotificationAuth = true
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            if settings.authorizationStatus == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
            }
        }
    }

    @MainActor
    func postBackgroundNotificationIfNeeded(title: String, body: String, itemId: UUID) {
        guard UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "lc.download.\(itemId.uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    @MainActor
    @discardableResult
    public func enqueueAppDownload(
        url: URL,
        displayName: String,
        iconURL: URL? = nil,
        sourceURL: String? = nil,
        version: String? = nil,
        buildVersion: String? = nil,
        targetAppBundleId: String? = nil,
        targetRelativePath: String? = nil,
        ignoreUpdateKeyAfterInstall: String? = nil,
        expectedBytes: Int64? = nil
    ) -> LCDownloadTaskItem {
        ensureItemsHydrated()
        requestNotificationPermissionLazilyIfNeeded()

        let targetId = targetRelativePath ?? targetAppBundleId
        let matchingKeys = Set([targetRelativePath, targetAppBundleId].compactMap { value -> String? in
            guard let value, !value.isEmpty else { return nil }
            return value
        })

        // Deduplicate by (url, targetId) so updating two clones with the same IPA URL does not collide.
        if let idx = items.firstIndex(where: { $0.url == url && $0.targetBundleId == targetId && $0.state.isActive }) {
            if let ignoreUpdateKeyAfterInstall,
               case let .ipa(sURL, ver, build, tId, existingIgnore) = items[idx].kind,
               existingIgnore != ignoreUpdateKeyAfterInstall {
                items[idx].kind = .ipa(
                    sourceURL: sURL,
                    version: ver,
                    buildVersion: build,
                    targetAppBundleId: tId,
                    ignoreUpdateKeyAfterInstall: ignoreUpdateKeyAfterInstall
                )
                persistQueue()
            }
            cancelPillAutoDismiss()
            isPillDismissed = false
            return items[idx]
        }

        // Prevent two different versions (including paused tasks) of the same target app from racing.
        if !matchingKeys.isEmpty {
            let conflicting = items.filter { item in
                guard let existingTarget = item.targetBundleId, matchingKeys.contains(existingTarget) else {
                    return false
                }
                return (item.url != url || existingTarget != targetId) && (item.state.isActive || item.state == .paused)
            }
            for item in conflicting {
                if case .installing = item.state {
                    // Installation is already writing to disk; keep the in-flight install alive.
                    cancelPillAutoDismiss()
                    isPillDismissed = false
                    return item
                }
                cancel(item)
            }
        }

        let item = LCDownloadTaskItem(
            id: UUID(),
            url: url,
            displayName: displayName.isEmpty ? url.lastPathComponent : displayName,
            iconURL: iconURL,
            kind: .ipa(
                sourceURL: sourceURL,
                version: version,
                buildVersion: buildVersion,
                targetAppBundleId: targetId,
                ignoreUpdateKeyAfterInstall: ignoreUpdateKeyAfterInstall
            ),
            state: .downloading,
            progress: 0,
            receivedBytes: 0,
            totalBytes: expectedBytes ?? 0,
            taskIdentifier: nil,
            createdAt: Date()
        )
        return startTask(for: item, expectedBytes: expectedBytes)
    }

    @MainActor
    @discardableResult
    public func enqueueModuleDownload(url: URL, displayName: String? = nil, destinationFolder: URL) -> LCDownloadTaskItem {
        ensureItemsHydrated()
        requestNotificationPermissionLazilyIfNeeded()

        let targetKind = LCDownloadKind.module(destinationFolderPath: destinationFolder.path)
        if let existing = items.first(where: { $0.url == url && $0.kind == targetKind && $0.state.isActive }) {
            cancelPillAutoDismiss()
            isPillDismissed = false
            return existing
        }
        let item = LCDownloadTaskItem(
            id: UUID(),
            url: url,
            displayName: (displayName?.isEmpty == false ? displayName! : url.lastPathComponent),
            iconURL: nil,
            kind: .module(destinationFolderPath: destinationFolder.path),
            state: .downloading,
            progress: 0,
            receivedBytes: 0,
            totalBytes: 0,
            taskIdentifier: nil,
            createdAt: Date()
        )
        return startTask(for: item, expectedBytes: nil)
    }

    /// Routes local `.ipa` / `.tipa` imports through the unified download/install queue so they
    /// appear in `LCDownloadPillBar` and `LCDownloadQueueSheet` with stage progress.
    @MainActor
    @discardableResult
    func enqueueLocalIPAInstall(
        url: URL,
        displayName: String? = nil,
        deleteSourceOnFinish: Bool = false,
        forceEdit: Bool = false,
        chooseAppToReplace: (@MainActor ([AppReplaceOption]) async -> AppReplaceOption?)? = nil
    ) -> LCDownloadTaskItem {
        ensureItemsHydrated()

        let resolvedTitle: String = {
            if let displayName, !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return displayName
            }
            let stem = url.deletingPathExtension().lastPathComponent
            return stem.isEmpty ? url.lastPathComponent : stem
        }()

        let item = LCDownloadTaskItem(
            id: UUID(),
            url: url,
            displayName: resolvedTitle,
            iconURL: nil,
            kind: .ipa(
                sourceURL: nil,
                version: nil,
                buildVersion: nil,
                targetAppBundleId: nil,
                ignoreUpdateKeyAfterInstall: nil
            ),
            state: .installing("Preparing…"),
            progress: 0,
            receivedBytes: 0,
            totalBytes: 0,
            taskIdentifier: nil,
            createdAt: Date()
        )
        items.insert(item, at: 0)
        progressStore.updateStage(id: item.id, progress: 0.02, detail: "Preparing…")
        cancelPillAutoDismiss()
        isPillDismissed = false
        persistQueue()

        let itemId = item.id
        let shouldEdit = forceEdit || LCUtils.appGroupUserDefault.bool(forKey: "LCEditBeforeInstall")

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.lock.withLock { _ = self.inFlightDeliveryItemIds.insert(itemId) }
            defer {
                self.lock.withLock { _ = self.inFlightDeliveryItemIds.remove(itemId) }
            }

            do {
                if shouldEdit {
                    let stagedSession = try await LCAppInstaller.stageIPA(
                        at: url,
                        sourceIPAURLToDeleteOnFinish: deleteSourceOnFinish ? url : nil,
                        progressHandler: { [weak self] fraction, label in
                            guard let self else { return }
                            self.updateInstallProgress(itemId: itemId, fraction: fraction, phase: label)
                        }
                    )
                    if deleteSourceOnFinish {
                        try? FileManager.default.removeItem(at: url)
                    }
                    let originalBundleId = LCAppInfo(bundlePath: stagedSession.stagedAppURL.path)?.bundleIdentifier()
                    let request = LCPendingDownloadPreInstallRequest(
                        downloadItemId: itemId,
                        session: stagedSession,
                        originalBundleId: originalBundleId,
                        sourceURL: nil,
                        sourceVersion: nil,
                        sourceBuildVersion: nil,
                        targetRelPath: nil,
                        ignoreUpdateKeyAfterInstall: nil,
                        chooseAppToReplace: chooseAppToReplace
                    )
                    await self.enqueuePreInstallRequest(request)
                    return
                }

                defer {
                    if deleteSourceOnFinish {
                        try? FileManager.default.removeItem(at: url)
                    }
                }

                let outcome = try await LCAppInstaller.installIPA(
                    at: url,
                    chooseAppToReplace: chooseAppToReplace,
                    progressHandler: { [weak self] fraction, label in
                        guard let self else { return }
                        self.updateInstallProgress(itemId: itemId, fraction: fraction, phase: label)
                    }
                )

                if outcome.installedApp == nil && outcome.warningMessage == nil {
                    // User cancelled installation or authentication.
                    self.items.removeAll { $0.id == itemId }
                    self.progressStore.clear(id: itemId)
                    self.persistQueue()
                    return
                }

                if let liveIdx = self.items.firstIndex(where: { $0.id == itemId }) {
                    self.items[liveIdx].progress = 1.0
                    self.items[liveIdx].state = .completed
                    self.progressStore.updateStage(id: itemId, progress: 1.0, detail: "Installed")
                    self.progressSubject.send((itemId, 1.0))
                    self.persistQueue()
                    self.postBackgroundNotificationIfNeeded(
                        title: "Installed \(self.items[liveIdx].displayName)",
                        body: "Finished installing in LiveContainer.",
                        itemId: itemId
                    )
                    self.scheduleCompletedPillAutoDismissIfIdle()
                }

                if let warning = outcome.warningMessage {
                    self.showAlert(
                        title: outcome.installedApp != nil ? "Warning" : "lc.common.error".loc,
                        message: warning
                    )
                }
            } catch {
                if deleteSourceOnFinish {
                    try? FileManager.default.removeItem(at: url)
                }
                if let liveIdx = self.items.firstIndex(where: { $0.id == itemId }) {
                    self.items[liveIdx].state = .failed(error.localizedDescription)
                    self.progressStore.updateStage(id: itemId, progress: 0, detail: error.localizedDescription)
                    self.persistQueue()
                    self.postBackgroundNotificationIfNeeded(
                        title: "Download Failed: \(self.items[liveIdx].displayName)",
                        body: error.localizedDescription,
                        itemId: itemId
                    )
                }
                self.showAlert(title: "lc.common.error".loc, message: error.localizedDescription)
            }
        }

        return item
    }

    @MainActor
    private func startTask(for item: LCDownloadTaskItem, expectedBytes: Int64?) -> LCDownloadTaskItem {
        var newItem = item

        // Disk-space pre-flight check before starting a download.
        let estimatedBytes: Int64? = {
            if let expectedBytes, expectedBytes > 0 { return expectedBytes }
            if item.totalBytes > 0 { return item.totalBytes }
            return nil
        }()
        do {
            try LCAppInstaller.checkAvailableDiskSpace(expectedBytes: estimatedBytes, at: LCPath.bundlePath)
        } catch {
            newItem.state = .failed(error.localizedDescription)
            newItem.taskIdentifier = nil
            if let index = items.firstIndex(where: { $0.id == newItem.id }) {
                items[index] = newItem
            } else {
                items.insert(newItem, at: 0)
            }
            progressStore.updateStage(id: newItem.id, progress: 0, detail: error.localizedDescription)
            cancelPillAutoDismiss()
            isPillDismissed = false
            persistQueue()
            showAlert(title: "lc.common.error".loc, message: error.localizedDescription)
            return newItem
        }

        let resumeData = consumeResumeData(for: item.id)
        let task: URLSessionDownloadTask
        if let resumeData {
            task = backgroundSession.downloadTask(withResumeData: resumeData)
        } else {
            task = backgroundSession.downloadTask(with: item.url)
        }
        newItem.taskIdentifier = task.taskIdentifier
        newItem.state = .downloading

        lock.withLock {
            taskIdToItemId[task.taskIdentifier] = newItem.id
            throughputByItemId.removeValue(forKey: newItem.id)
            lastProgressPublish.removeValue(forKey: newItem.id)
        }

        if let index = items.firstIndex(where: { $0.id == newItem.id }) {
            items[index] = newItem
        } else {
            items.insert(newItem, at: 0)
        }
        let initialDetail = Self.formatByteProgress(received: newItem.receivedBytes, total: newItem.totalBytes)
        progressStore.update(id: newItem.id, progress: newItem.progress, detail: initialDetail, speedText: "")
        progressSubject.send((newItem.id, newItem.progress))
        cancelPillAutoDismiss()
        isPillDismissed = false
        persistQueue()
        task.resume()
        return newItem
    }

    @MainActor
    public func pause(_ item: LCDownloadTaskItem) {
        guard let taskId = item.taskIdentifier else { return }
        backgroundSession.getAllTasks { [weak self] tasks in
            guard let self, let dlTask = tasks.first(where: { $0.taskIdentifier == taskId }) as? URLSessionDownloadTask else {
                return
            }
            dlTask.cancel { resumeData in
                if let resumeData {
                    self.storeResumeData(resumeData, for: item.id)
                }
                Task { @MainActor in
                    self.lock.withLock {
                        _ = self.taskIdToItemId.removeValue(forKey: taskId)
                        self.throughputByItemId.removeValue(forKey: item.id)
                    }
                    if let index = self.items.firstIndex(where: { $0.id == item.id }) {
                        if let counts = self.latestByteCounts[item.id] {
                            self.items[index].receivedBytes = counts.received
                            self.items[index].totalBytes = counts.total
                            if counts.total > 0 {
                                self.items[index].progress = min(max(Double(counts.received) / Double(counts.total), 0), 1)
                            }
                        }
                        self.items[index].state = .paused
                        self.items[index].taskIdentifier = nil
                        let detail = Self.formatByteProgress(
                            received: self.items[index].receivedBytes,
                            total: self.items[index].totalBytes
                        )
                        self.progressStore.update(id: item.id, progress: self.items[index].progress, detail: detail, speedText: "")
                        self.persistQueue()
                    }
                }
            }
        }
    }

    @MainActor
    public func resume(_ item: LCDownloadTaskItem) {
        var copy = item
        copy.state = .downloading
        _ = startTask(for: copy, expectedBytes: copy.totalBytes > 0 ? copy.totalBytes : nil)
    }

    @MainActor
    public func retry(_ item: LCDownloadTaskItem) {
        removePersistedResumeData(for: item.id)
        var copy = item
        copy.progress = 0
        copy.receivedBytes = 0
        copy.state = .downloading
        latestByteCounts[item.id] = (0, copy.totalBytes)
        if copy.url.isFileURL {
            // Re-run local IPA install if the source file still exists.
            items.removeAll { $0.id == item.id }
            _ = enqueueLocalIPAInstall(url: copy.url, displayName: copy.displayName)
            return
        }
        _ = startTask(for: copy, expectedBytes: copy.totalBytes > 0 ? copy.totalBytes : nil)
    }

    @MainActor
    public func retryAllFailed() {
        let failedItems = items.filter {
            if case .failed = $0.state { return true }
            return false
        }
        for item in failedItems {
            retry(item)
        }
    }

    @MainActor
    public func cancel(_ item: LCDownloadTaskItem) {
        if let live = items.first(where: { $0.id == item.id }), case .installing = live.state {
            // Do not orphan an in-progress installation while files are being replaced/signed.
            return
        }
        if let taskId = item.taskIdentifier {
            backgroundSession.getAllTasks { tasks in
                tasks.first(where: { $0.taskIdentifier == taskId })?.cancel()
            }
            lock.withLock {
                _ = taskIdToItemId.removeValue(forKey: taskId)
            }
        }
        lock.withLock {
            throughputByItemId.removeValue(forKey: item.id)
            lastProgressPublish.removeValue(forKey: item.id)
        }
        removePersistedResumeData(for: item.id)
        latestByteCounts.removeValue(forKey: item.id)
        progressStore.clear(id: item.id)
        items.removeAll { $0.id == item.id }
        persistQueue()
    }

    @MainActor
    public func removeFinishedItem(_ item: LCDownloadTaskItem) {
        guard item.state.isFinished || item.state == .paused else { return }
        cancel(item)
    }

    @MainActor
    public func clearCompleted() {
        let completedIds = items.filter { $0.state == .completed }.map(\.id)
        guard !completedIds.isEmpty else { return }
        for id in completedIds {
            removePersistedResumeData(for: id)
            latestByteCounts.removeValue(forKey: id)
            progressStore.clear(id: id)
        }
        items.removeAll { $0.state == .completed }
        persistQueue()
    }

}
