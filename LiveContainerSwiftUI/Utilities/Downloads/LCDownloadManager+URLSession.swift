//
//  LCDownloadManager+URLSession.swift
//  LiveContainerSwiftUI
//
//  URLSessionDownloadDelegate conformance, persistence, resume data, and post-download handling.
//

import Combine
import Foundation

extension LCDownloadManager: URLSessionDownloadDelegate {
    static var storeDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = caches.appendingPathComponent("LCDownloads", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static var metadataFileURL: URL {
        storeDirectory.appendingPathComponent("tasks.json")
    }

    private static func resumeFileURL(for itemId: UUID) -> URL {
        storeDirectory.appendingPathComponent("\(itemId.uuidString).resume")
    }

    /// Removes orphaned `.download` and `.resume` files in `Caches/LCDownloads` whose task IDs no longer appear in persisted tasks.
    nonisolated static func cleanupOrphanedDownloads(fileManager fm: FileManager = .default) {
        let dir = storeDirectory
        let persistedIDs: Set<String> = {
            guard let data = try? Data(contentsOf: metadataFileURL),
                  let decoded = try? JSONDecoder().decode([LCDownloadTaskItem].self, from: data) else {
                return []
            }
            return Set(decoded.filter { $0.state.isActive || $0.state == .paused }.map { $0.id.uuidString })
        }()

        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return
        }
        for fileURL in entries where fileURL.pathExtension == "download" || fileURL.pathExtension == "resume" {
            let stem = fileURL.deletingPathExtension().lastPathComponent
            if !persistedIDs.contains(stem) {
                try? fm.removeItem(at: fileURL)
            }
        }
    }

    @MainActor
    public func handleEventsForBackgroundSession(identifier: String, completionHandler: @escaping () -> Void) {
        ensureItemsHydrated()
        guard identifier == Self.sessionIdentifier else {
            completionHandler()
            return
        }
        bgCompletionHandler = completionHandler
        completeBackgroundSessionIfReady()
    }

    @MainActor
    private func completeBackgroundSessionIfReady() {
        let shouldFinish = lock.withLock { () -> Bool in
            guard didReceiveBackgroundEventsFinish && pendingBackgroundDeliveries == 0 else {
                return false
            }
            didReceiveBackgroundEventsFinish = false
            return true
        }
        guard shouldFinish, let handler = bgCompletionHandler else { return }
        bgCompletionHandler = nil
        handler()
    }

    @MainActor
    private func finishBackgroundDelivery(itemId: UUID?) {
        lock.withLock {
            pendingBackgroundDeliveries = max(0, pendingBackgroundDeliveries - 1)
            if let itemId {
                inFlightDeliveryItemIds.remove(itemId)
            }
        }
        completeBackgroundSessionIfReady()
    }

    func storeResumeData(_ data: Data, for itemId: UUID) {
        lock.withLock {
            resumeDataByItemId[itemId] = data
        }
        let fileURL = Self.resumeFileURL(for: itemId)
        persistSerialQueue.async {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    func consumeResumeData(for itemId: UUID) -> Data? {
        let inMemory = lock.withLock {
            resumeDataByItemId.removeValue(forKey: itemId)
        }
        let fileURL = Self.resumeFileURL(for: itemId)
        let resolved = inMemory ?? (try? Data(contentsOf: fileURL))
        persistSerialQueue.async {
            try? FileManager.default.removeItem(at: fileURL)
        }
        return resolved
    }

    func removePersistedResumeData(for itemId: UUID) {
        lock.withLock {
            _ = resumeDataByItemId.removeValue(forKey: itemId)
        }
        let fileURL = Self.resumeFileURL(for: itemId)
        persistSerialQueue.async {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    @MainActor
    func reconnectBackgroundSessionTasks() {
        ensureItemsHydrated()
        backgroundSession.getAllTasks { [weak self] activeTasks in
            guard let self else { return }
            let taskStatesById = Dictionary(uniqueKeysWithValues: activeTasks.map { ($0.taskIdentifier, $0.state) })
            Task { @MainActor in
                let inFlightIds = self.lock.withLock { self.inFlightDeliveryItemIds }
                let queuedEditIds = Set(
                    ([self.pendingPreInstallRequest].compactMap { $0?.downloadItemId })
                    + self.pendingPreInstallQueue.map(\.downloadItemId)
                )
                var didMutate = false

                for index in self.items.indices {
                    let itemId = self.items[index].id
                    if inFlightIds.contains(itemId) || queuedEditIds.contains(itemId) {
                        continue
                    }
                    if let tid = self.items[index].taskIdentifier, let runningState = taskStatesById[tid] {
                        self.lock.withLock {
                            self.taskIdToItemId[tid] = itemId
                        }
                        if runningState == .running {
                            if self.items[index].state != .downloading {
                                self.items[index].state = .downloading
                                didMutate = true
                            }
                        } else if runningState == .suspended {
                            if self.items[index].state != .paused {
                                self.items[index].state = .paused
                                didMutate = true
                            }
                        }
                    } else if case .downloading = self.items[index].state {
                        self.items[index].state = .failed("Download interrupted before completion.")
                        self.items[index].taskIdentifier = nil
                        didMutate = true
                    } else if case .installing = self.items[index].state {
                        self.items[index].state = .failed("Installation interrupted before completion.")
                        self.items[index].taskIdentifier = nil
                        didMutate = true
                    }
                }
                if didMutate {
                    self.persistQueue()
                }
            }
        }
    }

    @MainActor
    func persistQueue() {
        // Snapshot latest byte counts into persisted copies without mutating `@Published var items`.
        var snapshot = items.map { item -> LCDownloadTaskItem in
            var copy = item
            if let counts = latestByteCounts[item.id] {
                copy.receivedBytes = counts.received
                copy.totalBytes = counts.total
                if copy.state == .downloading || copy.state == .paused {
                    if counts.total > 0 {
                        copy.progress = min(max(Double(counts.received) / Double(counts.total), 0), 1)
                    }
                }
            }
            return copy
        }

        // Prioritize active/paused items over finished history when capping at 40 items.
        if snapshot.count > 40 {
            let liveItems = snapshot.filter { !$0.state.isFinished }
            let finishedItems = snapshot.filter { $0.state.isFinished }
            let remainingSlots = max(0, 40 - liveItems.count)
            snapshot = liveItems + Array(finishedItems.prefix(remainingSlots))
        }

        let validIds = Set(items.map(\.id))
        progressStore.prune(keeping: validIds)

        let destinationURL = Self.metadataFileURL
        let snapshotToPersist = snapshot
        persistSerialQueue.async {
            if let data = try? JSONEncoder().encode(snapshotToPersist) {
                try? data.write(to: destinationURL, options: .atomic)
            }
        }
    }

    @MainActor
    func updateInstallProgress(itemId: UUID, fraction: Double, phase: String) {
        let clamped = min(max(fraction, 0), 1)
        progressStore.updateStage(id: itemId, progress: clamped, detail: phase)
        progressSubject.send((itemId, clamped))
        // Only mutate `@Published var items` when the phase label transitions (never on fraction ticks).
        if let liveIdx = items.firstIndex(where: { $0.id == itemId }) {
            if case .installing(let currentPhase) = items[liveIdx].state, currentPhase == phase {
                return
            }
            items[liveIdx].state = .installing(phase)
        }
    }

    nonisolated static func formatByteProgress(received: Int64, total: Int64) -> String {
        if total > 0 {
            return "\(ByteCountFormatter.string(fromByteCount: received, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"
        } else if received > 0 {
            return ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
        }
        return "lc.download.downloading".loc
    }

    nonisolated private static func formatSpeedAndETA(bytesPerSecond: Double, remainingBytes: Int64) -> String {
        guard bytesPerSecond >= 1024 else { return "" }
        let speedStr = "\(ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file))/s"
        if remainingBytes > 0 {
            let seconds = Int((Double(remainingBytes) / bytesPerSecond).rounded())
            if seconds >= 3600 {
                let h = seconds / 3600
                let m = (seconds % 3600) / 60
                return "\(speedStr) · \(h)h \(m)m"
            } else if seconds >= 60 {
                let m = seconds / 60
                let s = seconds % 60
                return "\(speedStr) · \(m)m \(s)s"
            } else if seconds > 0 {
                return "\(speedStr) · \(seconds)s"
            }
        }
        return speedStr
    }

    // MARK: - URLSessionDownloadDelegate

    nonisolated public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        let update: (id: UUID, speed: Double)? = lock.withLock {
            guard let id = taskIdToItemId[downloadTask.taskIdentifier] else { return nil }
            let prevPublish = lastProgressPublish[id] ?? 0
            if now - prevPublish < 0.1 && totalBytesWritten != totalBytesExpectedToWrite {
                return nil
            }
            lastProgressPublish[id] = now

            var ewma: Double = 0
            if let prevSample = throughputByItemId[id] {
                let dt = now - prevSample.timestamp
                let dBytes = totalBytesWritten - prevSample.totalBytes
                if dt > 0.05 && dBytes >= 0 {
                    let instant = Double(dBytes) / dt
                    ewma = prevSample.ewmaBytesPerSecond > 0
                        ? (0.3 * instant + 0.7 * prevSample.ewmaBytesPerSecond)
                        : instant
                    throughputByItemId[id] = ThroughputSample(
                        timestamp: now,
                        totalBytes: totalBytesWritten,
                        ewmaBytesPerSecond: ewma
                    )
                } else {
                    ewma = prevSample.ewmaBytesPerSecond
                }
            } else {
                throughputByItemId[id] = ThroughputSample(
                    timestamp: now,
                    totalBytes: totalBytesWritten,
                    ewmaBytesPerSecond: 0
                )
            }
            return (id, ewma)
        }

        guard let update else { return }
        let ratio = totalBytesExpectedToWrite > 0
            ? min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0), 1)
            : 0
        let detail = Self.formatByteProgress(received: totalBytesWritten, total: totalBytesExpectedToWrite)
        let remaining = totalBytesExpectedToWrite > totalBytesWritten ? (totalBytesExpectedToWrite - totalBytesWritten) : 0
        let speedText = Self.formatSpeedAndETA(bytesPerSecond: update.speed, remainingBytes: remaining)

        // Update isolated @Observable progressStore + Combine subject ONLY — zero @Published items mutation!
        Task { @MainActor in
            self.latestByteCounts[update.id] = (totalBytesWritten, totalBytesExpectedToWrite)
            self.progressStore.update(id: update.id, progress: ratio, detail: detail, speedText: speedText)
            self.progressSubject.send((update.id, ratio))
        }
    }

    nonisolated public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let taskId = downloadTask.taskIdentifier
        let itemId: UUID? = lock.withLock {
            pendingBackgroundDeliveries += 1
            let resolved = taskIdToItemId[taskId]
            if let resolved {
                inFlightDeliveryItemIds.insert(resolved)
            }
            return resolved
        }

        if let httpResponse = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            let errMsg = "HTTP \(httpResponse.statusCode)"
            Task { @MainActor in
                defer { self.finishBackgroundDelivery(itemId: itemId) }
                self.ensureItemsHydrated()
                self.markDownloadFailed(itemId: itemId, taskId: taskId, message: errMsg)
            }
            return
        }

        // Move synchronously before returning because URLSession deletes `location` immediately on return.
        let fileId = itemId?.uuidString ?? UUID().uuidString
        let savedURL = Self.storeDirectory.appendingPathComponent("\(fileId).download")
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: savedURL.path) {
                try fm.removeItem(at: savedURL)
            }
            try fm.moveItem(at: location, to: savedURL)
        } catch {
            let msg = error.localizedDescription
            Task { @MainActor in
                defer { self.finishBackgroundDelivery(itemId: itemId) }
                self.ensureItemsHydrated()
                self.markDownloadFailed(itemId: itemId, taskId: taskId, message: msg)
            }
            return
        }

        let resolvedName = LCModuleFormatDetector.resolveDownloadedFileName(
            response: downloadTask.response,
            originalRequest: downloadTask.originalRequest,
            localFileURL: savedURL
        )
        Task { @MainActor in
            defer { self.finishBackgroundDelivery(itemId: itemId) }
            self.ensureItemsHydrated()
            await self.handleDownloadedFile(itemId: itemId, taskId: taskId, localFileURL: savedURL, suggestedFileName: resolvedName)
        }
    }

    nonisolated public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let nsError = error as NSError
        let taskId = task.taskIdentifier
        let itemId = lock.withLock {
            let id = taskIdToItemId.removeValue(forKey: taskId)
            if let id {
                throughputByItemId.removeValue(forKey: id)
            }
            return id
        }

        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        if let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data, let itemId {
            storeResumeData(resumeData, for: itemId)
        }
        let msg = error.localizedDescription
        Task { @MainActor in
            self.ensureItemsHydrated()
            self.markDownloadFailed(itemId: itemId, taskId: taskId, message: msg)
        }
    }

    nonisolated public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.withLock {
            didReceiveBackgroundEventsFinish = true
        }
        Task { @MainActor in
            self.ensureItemsHydrated()
            self.completeBackgroundSessionIfReady()
        }
    }

    @MainActor
    private func markDownloadFailed(itemId: UUID?, taskId: Int, message: String) {
        lock.withLock {
            _ = taskIdToItemId.removeValue(forKey: taskId)
            if let itemId {
                throughputByItemId.removeValue(forKey: itemId)
            }
        }
        let idx = itemId.flatMap { id in items.firstIndex { $0.id == id } }
            ?? items.firstIndex { $0.taskIdentifier == taskId }
        guard let idx else { return }
        if case .paused = items[idx].state { return }
        let targetId = items[idx].id
        if let counts = latestByteCounts[targetId] {
            items[idx].receivedBytes = counts.received
            items[idx].totalBytes = counts.total
        }
        items[idx].state = .failed(message)
        items[idx].taskIdentifier = nil
        progressStore.updateStage(id: targetId, progress: 0, detail: message)
        persistQueue()
        postBackgroundNotificationIfNeeded(
            title: "Download Failed: \(items[idx].displayName)",
            body: message,
            itemId: targetId
        )
    }

    @MainActor
    func enqueuePreInstallRequest(_ request: LCPendingDownloadPreInstallRequest) async {
        if pendingPreInstallRequest == nil {
            if let liveIdx = items.firstIndex(where: { $0.id == request.downloadItemId }) {
                items[liveIdx].state = .installing("Ready to edit…")
                progressStore.updateStage(id: request.downloadItemId, progress: 0.75, detail: "Ready to edit…")
                persistQueue()
            }
            if isQueueSheetPresented {
                isQueueSheetPresented = false
                try? await Task.sleep(for: .milliseconds(350))
            }
            pendingPreInstallRequest = request
        } else {
            pendingPreInstallQueue.append(request)
            if let liveIdx = items.firstIndex(where: { $0.id == request.downloadItemId }) {
                items[liveIdx].state = .installing("Waiting to edit…")
                progressStore.updateStage(id: request.downloadItemId, progress: 0.75, detail: "Waiting to edit…")
                persistQueue()
            }
        }
    }

    @MainActor
    private func presentNextPendingPreInstallIfNeeded() {
        guard pendingPreInstallRequest == nil, !pendingPreInstallQueue.isEmpty else { return }
        let next = pendingPreInstallQueue.removeFirst()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, self.pendingPreInstallRequest == nil else {
                self?.pendingPreInstallQueue.insert(next, at: 0)
                return
            }
            if let liveIdx = self.items.firstIndex(where: { $0.id == next.downloadItemId }) {
                self.items[liveIdx].state = .installing("Ready to edit…")
                self.progressStore.updateStage(id: next.downloadItemId, progress: 0.75, detail: "Ready to edit…")
                self.persistQueue()
            }
            if self.isQueueSheetPresented {
                self.isQueueSheetPresented = false
                try? await Task.sleep(for: .milliseconds(350))
            }
            self.pendingPreInstallRequest = next
        }
    }

    @MainActor
    private func handleDownloadedFile(itemId: UUID?, taskId: Int, localFileURL: URL, suggestedFileName: String) async {
        defer { try? FileManager.default.removeItem(at: localFileURL) }
        lock.withLock {
            _ = taskIdToItemId.removeValue(forKey: taskId)
            if let itemId {
                throughputByItemId.removeValue(forKey: itemId)
            }
        }
        guard let idx = (itemId.flatMap { id in items.firstIndex { $0.id == id } } ?? items.firstIndex { $0.taskIdentifier == taskId }) else {
            return
        }
        let item = items[idx]
        removePersistedResumeData(for: item.id)

        if let counts = latestByteCounts[item.id] {
            items[idx].receivedBytes = counts.received
            items[idx].totalBytes = counts.total
        }
        items[idx].taskIdentifier = nil
        items[idx].state = .installing("Unpacking…")
        progressStore.updateStage(id: item.id, progress: 0.05, detail: "Unpacking…")
        progressSubject.send((item.id, 0.05))
        persistQueue()

        do {
            switch item.kind {
            case let .ipa(sourceURL, version, buildVersion, targetAppId, ignoreUpdateKeyAfterInstall):
                let allApps = DataManager.shared.model.apps + DataManager.shared.model.hiddenApps
                let targetRelPath = allApps.first {
                    $0.appInfo.relativeBundlePath == targetAppId || $0.appInfo.bundleIdentifier() == targetAppId
                }?.appInfo.relativeBundlePath ?? targetAppId

                let shouldEditBeforeInstall = LCUtils.appGroupUserDefault.bool(forKey: "LCEditBeforeInstall")
                if shouldEditBeforeInstall {
                    let stagedSession = try await LCAppInstaller.stageIPA(
                        at: localFileURL,
                        sourceIPAURLToDeleteOnFinish: nil,
                        progressHandler: { [weak self] fraction, label in
                            guard let self else { return }
                            self.updateInstallProgress(itemId: item.id, fraction: fraction, phase: label)
                        }
                    )
                    let originalBundleId = LCAppInfo(bundlePath: stagedSession.stagedAppURL.path)?.bundleIdentifier()
                    let request = LCPendingDownloadPreInstallRequest(
                        downloadItemId: item.id,
                        session: stagedSession,
                        originalBundleId: originalBundleId,
                        sourceURL: sourceURL,
                        sourceVersion: version,
                        sourceBuildVersion: buildVersion,
                        targetRelPath: targetRelPath,
                        ignoreUpdateKeyAfterInstall: ignoreUpdateKeyAfterInstall
                    )
                    await enqueuePreInstallRequest(request)
                    return
                }

                let outcome = try await LCAppInstaller.installIPA(
                    at: localFileURL,
                    sourceURL: sourceURL,
                    sourceVersion: version,
                    sourceBuildVersion: buildVersion,
                    preferredTargetRelativePath: targetRelPath,
                    ignoreUpdateKeyAfterInstall: ignoreUpdateKeyAfterInstall,
                    progressHandler: { [weak self] fraction, label in
                        guard let self else { return }
                        self.updateInstallProgress(itemId: item.id, fraction: fraction, phase: label)
                    }
                )
                if let liveIdx = items.firstIndex(where: { $0.id == item.id }) {
                    items[liveIdx].progress = 1.0
                    items[liveIdx].state = .completed
                    progressStore.updateStage(id: item.id, progress: 1.0, detail: "Installed")
                    progressSubject.send((item.id, 1.0))
                    persistQueue()
                    postBackgroundNotificationIfNeeded(
                        title: "Installed \(items[liveIdx].displayName)",
                        body: "Finished installing in LiveContainer.",
                        itemId: item.id
                    )
                    scheduleCompletedPillAutoDismissIfIdle()
                }
                if let warning = outcome.warningMessage {
                    showAlert(
                        title: outcome.installedApp != nil ? "Warning" : "lc.common.error".loc,
                        message: warning
                    )
                }
            case let .module(destinationFolderPath):
                updateInstallProgress(itemId: item.id, fraction: 0.1, phase: "Unpacking module…")
                let result = try await LCModuleInstallService.installDownloadedModule(
                    at: localFileURL,
                    resolvedFileName: suggestedFileName,
                    destinationFolder: URL(fileURLWithPath: destinationFolderPath, isDirectory: true),
                    progressHandler: { [weak self] prog in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.updateInstallProgress(itemId: item.id, fraction: prog.fraction, phase: prog.status)
                        }
                    }
                )
                if let liveIdx = items.firstIndex(where: { $0.id == item.id }) {
                    items[liveIdx].progress = 1.0
                    items[liveIdx].state = .completed
                    progressStore.updateStage(id: item.id, progress: 1.0, detail: "Installed")
                    progressSubject.send((item.id, 1.0))
                    persistQueue()
                    postBackgroundNotificationIfNeeded(
                        title: "Installed \(items[liveIdx].displayName)",
                        body: "Finished installing module.",
                        itemId: item.id
                    )
                    scheduleCompletedPillAutoDismissIfIdle()
                }
                if let signingWarning = result.signingWarning {
                    showAlert(title: "Warning", message: signingWarning)
                }
            }
        } catch {
            if let liveIdx = items.firstIndex(where: { $0.id == item.id }) {
                items[liveIdx].state = .failed(error.localizedDescription)
                progressStore.updateStage(id: item.id, progress: 0, detail: error.localizedDescription)
                persistQueue()
                postBackgroundNotificationIfNeeded(
                    title: "Download Failed: \(items[liveIdx].displayName)",
                    body: error.localizedDescription,
                    itemId: item.id
                )
            }
        }
    }

    @MainActor
    func finalizePendingPreInstall(_ request: LCPendingDownloadPreInstallRequest) async {
        defer {
            request.session.cleanup(deleteSourceIPA: false)
            presentNextPendingPreInstallIfNeeded()
        }
        do {
            let finalBundleId = LCAppInfo(bundlePath: request.session.stagedAppURL.path)?.bundleIdentifier()
            let didChangeBundleId: Bool = {
                guard let orig = request.originalBundleId, let updated = finalBundleId else { return false }
                return orig != updated
            }()
            let effectiveTargetRelPath = didChangeBundleId ? nil : request.targetRelPath

            let outcome = try await LCAppInstaller.finalizeStagedInstall(
                session: request.session,
                sourceURL: request.sourceURL,
                sourceVersion: request.sourceVersion,
                sourceBuildVersion: request.sourceBuildVersion,
                preferredTargetRelativePath: effectiveTargetRelPath,
                ignoreUpdateKeyAfterInstall: request.ignoreUpdateKeyAfterInstall,
                chooseAppToReplace: request.chooseAppToReplace,
                progressHandler: { [weak self] fraction, label in
                    guard let self else { return }
                    self.updateInstallProgress(itemId: request.downloadItemId, fraction: fraction, phase: label)
                }
            )

            if outcome.installedApp == nil && outcome.warningMessage == nil {
                items.removeAll { $0.id == request.downloadItemId }
                progressStore.clear(id: request.downloadItemId)
                persistQueue()
                return
            }

            if let liveIdx = items.firstIndex(where: { $0.id == request.downloadItemId }) {
                items[liveIdx].progress = 1.0
                items[liveIdx].state = .completed
                progressStore.updateStage(id: request.downloadItemId, progress: 1.0, detail: "Installed")
                progressSubject.send((request.downloadItemId, 1.0))
                persistQueue()
                postBackgroundNotificationIfNeeded(
                    title: "Installed \(items[liveIdx].displayName)",
                    body: "Finished installing in LiveContainer.",
                    itemId: request.downloadItemId
                )
                scheduleCompletedPillAutoDismissIfIdle()
            }
            if let warning = outcome.warningMessage {
                showAlert(
                    title: outcome.installedApp != nil ? "Warning" : "lc.common.error".loc,
                    message: warning
                )
            }
        } catch {
            if let liveIdx = items.firstIndex(where: { $0.id == request.downloadItemId }) {
                items[liveIdx].state = .failed(error.localizedDescription)
                progressStore.updateStage(id: request.downloadItemId, progress: 0, detail: error.localizedDescription)
                persistQueue()
                postBackgroundNotificationIfNeeded(
                    title: "Download Failed: \(items[liveIdx].displayName)",
                    body: error.localizedDescription,
                    itemId: request.downloadItemId
                )
            }
            showAlert(title: "lc.common.error".loc, message: error.localizedDescription)
        }
    }

    @MainActor
    func cancelPendingPreInstall(_ request: LCPendingDownloadPreInstallRequest) {
        if pendingPreInstallRequest?.id == request.id {
            pendingPreInstallRequest = nil
        }
        pendingPreInstallQueue.removeAll { $0.id == request.id }
        request.session.cleanup(deleteSourceIPA: true)
        if let liveIdx = items.firstIndex(where: { $0.id == request.downloadItemId }),
           case .installing = items[liveIdx].state {
            items[liveIdx].state = .failed("Installation cancelled.")
            progressStore.updateStage(id: request.downloadItemId, progress: 0, detail: "Installation cancelled.")
            persistQueue()
        }
        presentNextPendingPreInstallIfNeeded()
    }
}
