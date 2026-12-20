//
//  LCAppStorageSizeStore.swift
//  LiveContainerSwiftUI
//

import Combine
import Foundation

struct LCAppSizeSnapshot: Codable, Equatable, Sendable {
    let appBytes: Int64
    let dataBytesByContainer: [String: Int64]
    let totalDataBytes: Int64
    let bundleModTime: TimeInterval
    let computedAt: TimeInterval

    var totalBytes: Int64 {
        appBytes + totalDataBytes
    }
}

private struct LCStorageContainerScanTarget: Sendable {
    let folderName: String
    let containerURL: URL
}

private struct LCStorageScanJob: Sendable {
    let key: String
    let generation: UInt64
    let highPriority: Bool
    let bundlePath: String?
    let isBuiltInSideStore: Bool
    let containers: [LCStorageContainerScanTarget]
    let cachedAppBytes: Int64?
    let cachedBundleModTime: TimeInterval?
    let forceBundleRescan: Bool
}

private actor LCAppStorageScanner {
    private let maxConcurrentScans = 2
    private var activeTasks: [String: Task<Void, Never>] = [:]
    private var highPriorityQueue: [(LCStorageScanJob, @Sendable (String, UInt64, LCAppSizeSnapshot) -> Void)] = []
    private var normalPriorityQueue: [(LCStorageScanJob, @Sendable (String, UInt64, LCAppSizeSnapshot) -> Void)] = []

    func enqueue(
        _ job: LCStorageScanJob,
        onComplete: @escaping @Sendable (String, UInt64, LCAppSizeSnapshot) -> Void
    ) {
        // Remove any older queued job for the same key.
        highPriorityQueue.removeAll { $0.0.key == job.key }
        normalPriorityQueue.removeAll { $0.0.key == job.key }

        // If an older scan is already running for this key and priority/invalidation changed, cancel it.
        if let existingTask = activeTasks[job.key] {
            if job.forceBundleRescan || job.highPriority {
                existingTask.cancel()
                activeTasks.removeValue(forKey: job.key)
            } else {
                return
            }
        }

        if job.highPriority {
            highPriorityQueue.append((job, onComplete))
        } else {
            normalPriorityQueue.append((job, onComplete))
        }

        drainQueue()
    }

    func cancel(key: String) {
        highPriorityQueue.removeAll { $0.0.key == key }
        normalPriorityQueue.removeAll { $0.0.key == key }
        if let task = activeTasks.removeValue(forKey: key) {
            task.cancel()
            drainQueue()
        }
    }

    func cancelAll() {
        highPriorityQueue.removeAll()
        normalPriorityQueue.removeAll()
        for (_, task) in activeTasks {
            task.cancel()
        }
        activeTasks.removeAll()
    }

    private func drainQueue() {
        while activeTasks.count < maxConcurrentScans {
            let entry: (LCStorageScanJob, @Sendable (String, UInt64, LCAppSizeSnapshot) -> Void)
            if !highPriorityQueue.isEmpty {
                entry = highPriorityQueue.removeFirst()
            } else if !normalPriorityQueue.isEmpty {
                entry = normalPriorityQueue.removeFirst()
            } else {
                break
            }

            let nextJob = entry.0
            let onComplete = entry.1
            let key = nextJob.key
            let priority: TaskPriority = nextJob.highPriority ? .userInitiated : .utility
            let task = Task.detached(priority: priority) { [weak self] in
                guard let snapshot = Self.computeSnapshot(for: nextJob) else {
                    await self?.didFinish(key: key, generation: nextJob.generation, snapshot: nil, onComplete: onComplete)
                    return
                }
                await self?.didFinish(key: key, generation: nextJob.generation, snapshot: snapshot, onComplete: onComplete)
            }
            activeTasks[key] = task
        }
    }

    private func didFinish(
        key: String,
        generation: UInt64,
        snapshot: LCAppSizeSnapshot?,
        onComplete: @Sendable (String, UInt64, LCAppSizeSnapshot) -> Void
    ) {
        activeTasks.removeValue(forKey: key)
        if let snapshot {
            onComplete(key, generation, snapshot)
        }
        drainQueue()
    }

    private nonisolated static func computeSnapshot(for job: LCStorageScanJob) -> LCAppSizeSnapshot? {
        if Task.isCancelled { return nil }

        let generatedExclusions: Set<String> = [
            "LCAppIconLight.png",
            "LCAppIconDark.png",
            "LiveContainer.tmp"
        ]

        var appBytes: Int64 = 0
        var bundleModTime: TimeInterval = 0

        if !job.isBuiltInSideStore, let bundlePath = job.bundlePath, !bundlePath.isEmpty {
            let bundleURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
            let modDate = (try? bundleURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            bundleModTime = modDate?.timeIntervalSince1970 ?? 0

            if !job.forceBundleRescan,
               let cachedAppBytes = job.cachedAppBytes,
               let cachedMod = job.cachedBundleModTime,
               bundleModTime > 0,
               abs(bundleModTime - cachedMod) < 0.001 {
                appBytes = cachedAppBytes
            } else {
                guard let computed = LCAppStorageSizeStore.calculateAllocatedSize(
                    at: bundleURL,
                    excludingTopLevelNames: generatedExclusions
                ) else {
                    return nil
                }
                appBytes = computed
            }
        }

        if Task.isCancelled { return nil }

        let hostTmpDir = FileManager.default.temporaryDirectory
        var dataByContainer: [String: Int64] = [:]
        dataByContainer.reserveCapacity(job.containers.count)
        var totalDataBytes: Int64 = 0

        for target in job.containers {
            if Task.isCancelled { return nil }

            guard let containerBytes = LCAppStorageSizeStore.calculateAllocatedSize(at: target.containerURL) else {
                return nil
            }

            var guestTmpBytes: Int64 = 0
            if !target.folderName.isEmpty {
                let guestTmpURL = hostTmpDir.appendingPathComponent(target.folderName, isDirectory: true)
                if let tmpBytes = LCAppStorageSizeStore.calculateAllocatedSize(at: guestTmpURL) {
                    guestTmpBytes = tmpBytes
                } else {
                    return nil
                }
            }

            let combined = containerBytes + guestTmpBytes
            dataByContainer[target.folderName] = combined
            totalDataBytes += combined
        }

        if Task.isCancelled { return nil }

        return LCAppSizeSnapshot(
            appBytes: appBytes,
            dataBytesByContainer: dataByContainer,
            totalDataBytes: totalDataBytes,
            bundleModTime: bundleModTime,
            computedAt: Date().timeIntervalSince1970
        )
    }
}

@MainActor
final class LCAppStorageSizeStore {
    static let shared = LCAppStorageSizeStore()

    nonisolated static let cacheFileName = "LCAppStorageSizeCache.json"

    private final class WeakAppBox {
        weak var app: LCAppModel?
        init(_ app: LCAppModel) { self.app = app }
    }

    private struct PreservedBundleSize {
        let appBytes: Int64
        let bundleModTime: TimeInterval
    }

    private var snapshots: [String: LCAppSizeSnapshot] = [:]
    private var subjects: [String: PassthroughSubject<LCAppSizeSnapshot?, Never>] = [:]
    private var generations: [String: UInt64] = [:]
    private var staleKeys: Set<String> = []
    private var dirtyBundleKeys: Set<String> = []
    private var preservedBundles: [String: PreservedBundleSize] = [:]
    private var containerToKeys: [String: Set<String>] = [:]
    private var trackedApps: [String: WeakAppBox] = [:]

    private let scanner = LCAppStorageScanner()
    private var persistTask: Task<Void, Never>?
    private let freshnessTTL: TimeInterval = 45

    private static var cacheFileURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(cacheFileName)
    }

    private init() {
        hydrateFromDisk()
    }

    // MARK: - Public API

    func snapshot(for app: LCAppModel) -> LCAppSizeSnapshot? {
        let key = cacheKey(for: app)
        registerTrackedApp(app, for: key)
        return snapshots[key]
    }

    func totalBytes(for app: LCAppModel) -> Int64 {
        guard let snap = snapshot(for: app) else { return 0 }
        return snap.appBytes + snap.totalDataBytes
    }

    func subscribe(
        for app: LCAppModel,
        handler: @escaping @MainActor (LCAppSizeSnapshot?) -> Void
    ) -> AnyCancellable {
        let key = cacheKey(for: app)
        registerTrackedApp(app, for: key)
        let subject = subjectForKey(key)
        return subject.sink { snapshot in
            MainActor.assumeIsolated {
                handler(snapshot)
            }
        }
    }

    func requestScan(for app: LCAppModel, highPriority: Bool = false) {
        guard let job = buildScanJobIfNeeded(for: app, highPriority: highPriority) else {
            return
        }

        Task { [weak self] in
            guard let self else { return }
            await self.scanner.enqueue(job) { [weak self] completedKey, completedGen, snapshot in
                Task { @MainActor [weak self] in
                    self?.applyScanResult(key: completedKey, generation: completedGen, snapshot: snapshot)
                }
            }
        }
    }

    private func buildScanJobIfNeeded(for app: LCAppModel, highPriority: Bool) -> LCStorageScanJob? {
        let key = cacheKey(for: app)
        registerTrackedApp(app, for: key)

        let internalContainers = app.uiContainers.filter { $0.storageBookMark == nil }
        let expectedFolders = Set(internalContainers.map(\.folderName))

        let existing = snapshots[key]
        let isStale = staleKeys.contains(key) || dirtyBundleKeys.contains(key)
        let now = Date().timeIntervalSince1970

        if !isStale,
           let existing,
           Set(existing.dataBytesByContainer.keys) == expectedFolders,
           (now - existing.computedAt) < freshnessTTL {
            return nil
        }

        let generation = generations[key, default: 0]
        let forceBundle = dirtyBundleKeys.contains(key)
        let cachedAppBytes: Int64?
        let cachedModTime: TimeInterval?
        if let existing {
            cachedAppBytes = existing.appBytes
            cachedModTime = existing.bundleModTime
        } else if let preserved = preservedBundles[key] {
            cachedAppBytes = preserved.appBytes
            cachedModTime = preserved.bundleModTime
        } else {
            cachedAppBytes = nil
            cachedModTime = nil
        }

        return LCStorageScanJob(
            key: key,
            generation: generation,
            highPriority: highPriority,
            bundlePath: app.appInfo.bundlePath(),
            isBuiltInSideStore: app.appInfo is BuiltInSideStoreAppInfo,
            containers: internalContainers.map {
                LCStorageContainerScanTarget(folderName: $0.folderName, containerURL: $0.containerURL)
            },
            cachedAppBytes: cachedAppBytes,
            cachedBundleModTime: cachedModTime,
            forceBundleRescan: forceBundle
        )
    }

    func invalidateApp(relativeBundlePath: String, includeBundle: Bool = true) {
        guard !relativeBundlePath.isEmpty else { return }
        generations[relativeBundlePath, default: 0] &+= 1
        staleKeys.insert(relativeBundlePath)

        if includeBundle {
            dirtyBundleKeys.insert(relativeBundlePath)
            preservedBundles.removeValue(forKey: relativeBundlePath)
            snapshots.removeValue(forKey: relativeBundlePath)
            subjects[relativeBundlePath]?.send(nil)
        } else if let existing = snapshots[relativeBundlePath] {
            preservedBundles[relativeBundlePath] = PreservedBundleSize(
                appBytes: existing.appBytes,
                bundleModTime: existing.bundleModTime
            )
        }

        schedulePersist()

        var jobToEnqueue: LCStorageScanJob?
        if let app = trackedApps[relativeBundlePath]?.app {
            let bundleExists: Bool
            if let bp = app.appInfo.bundlePath(), !bp.isEmpty {
                bundleExists = FileManager.default.fileExists(atPath: bp)
            } else {
                bundleExists = false
            }
            if bundleExists || !includeBundle {
                jobToEnqueue = buildScanJobIfNeeded(for: app, highPriority: true)
            }
        }

        let job = jobToEnqueue
        Task { [weak self] in
            guard let self else { return }
            await self.scanner.cancel(key: relativeBundlePath)
            if let job {
                await self.scanner.enqueue(job) { [weak self] completedKey, completedGen, snapshot in
                    Task { @MainActor [weak self] in
                        self?.applyScanResult(key: completedKey, generation: completedGen, snapshot: snapshot)
                    }
                }
            }
        }
    }

    func invalidateContainer(folderName: String) {
        guard !folderName.isEmpty else { return }

        var affectedKeys = containerToKeys[folderName] ?? []
        for (key, snap) in snapshots where snap.dataBytesByContainer[folderName] != nil {
            affectedKeys.insert(key)
        }
        for (key, box) in trackedApps {
            if let app = box.app,
               app.uiContainers.contains(where: { $0.folderName == folderName }) {
                affectedKeys.insert(key)
            }
        }

        for key in affectedKeys {
            invalidateApp(relativeBundlePath: key, includeBundle: false)
        }
    }

    func invalidateAllData() {
        var allKeys = Set(snapshots.keys)
        allKeys.formUnion(trackedApps.keys)
        allKeys.formUnion(subjects.keys)

        for key in allKeys {
            generations[key, default: 0] &+= 1
            staleKeys.insert(key)
            if let existing = snapshots[key] {
                preservedBundles[key] = PreservedBundleSize(
                    appBytes: existing.appBytes,
                    bundleModTime: existing.bundleModTime
                )
            }
        }

        schedulePersist()

        var jobsToEnqueue: [LCStorageScanJob] = []
        for (_, box) in trackedApps {
            if let app = box.app, let job = buildScanJobIfNeeded(for: app, highPriority: false) {
                jobsToEnqueue.append(job)
            }
        }

        let jobs = jobsToEnqueue
        Task { [weak self] in
            guard let self else { return }
            await self.scanner.cancelAll()
            for job in jobs {
                await self.scanner.enqueue(job) { [weak self] completedKey, completedGen, snapshot in
                    Task { @MainActor [weak self] in
                        self?.applyScanResult(key: completedKey, generation: completedGen, snapshot: snapshot)
                    }
                }
            }
        }
    }

    nonisolated static func formatBytes(_ bytes: Int64) -> String {
        if bytes <= 0 {
            return "0 KB"
        }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - Shared Off-Main Disk Walker

    /// Walks `url` and sums allocated file bytes while deduplicating hard links per root,
    /// tolerating transient `ENOENT` mid-scan, and checking `Task.isCancelled` every 256 items.
    /// Returns `nil` if cancelled.
    nonisolated static func calculateAllocatedSize(
        at url: URL,
        excludingTopLevelNames: Set<String> = []
    ) -> Int64? {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return 0
        }

        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .fileSizeKey,
            .fileResourceIdentifierKey
        ]

        if !isDirectory.boolValue {
            do {
                let values = try url.resourceValues(forKeys: resourceKeys)
                guard values.isSymbolicLink != true, values.isRegularFile == true else {
                    return 0
                }
                let size = values.totalFileAllocatedSize
                    ?? values.fileAllocatedSize
                    ?? values.fileSize
                    ?? 0
                return Int64(size)
            } catch {
                return 0
            }
        }

        // If `url` itself is a symlink to a directory, do not follow symlinks blindly when walking container trees.
        if let rootValues = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]),
           rootValues.isSymbolicLink == true {
            return 0
        }

        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [],
            errorHandler: { _, _ in true }
        ) else {
            return 0
        }

        let rootPath = url.standardizedFileURL.path
        var seenResourceIDs = Set<NSObject>()
        var totalSize: Int64 = 0
        var counter = 0

        while let itemURL = enumerator.nextObject() as? URL {
            counter += 1
            if counter & 0xFF == 0, Task.isCancelled {
                return nil
            }

            if !excludingTopLevelNames.isEmpty {
                let parentPath = itemURL.deletingLastPathComponent().standardizedFileURL.path
                if parentPath == rootPath && excludingTopLevelNames.contains(itemURL.lastPathComponent) {
                    enumerator.skipDescendants()
                    continue
                }
            }

            let values: URLResourceValues
            do {
                values = try itemURL.resourceValues(forKeys: resourceKeys)
            } catch {
                if isNoSuchFileError(error) {
                    continue
                }
                continue
            }

            if values.isSymbolicLink == true {
                continue
            }
            guard values.isRegularFile == true else {
                continue
            }

            if let resourceID = values.fileResourceIdentifier as? NSObject {
                guard seenResourceIDs.insert(resourceID).inserted else {
                    continue
                }
            }

            let fileSize = values.totalFileAllocatedSize
                ?? values.fileAllocatedSize
                ?? values.fileSize
                ?? 0
            totalSize += Int64(fileSize)
        }

        return totalSize
    }

    nonisolated static func isNoSuchFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            return nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError
        }
        if nsError.domain == NSPOSIXErrorDomain {
            return nsError.code == Int(POSIXErrorCode.ENOENT.rawValue)
        }
        return false
    }

    // MARK: - Internal Helpers

    private func cacheKey(for app: LCAppModel) -> String {
        if let rel = app.appInfo.relativeBundlePath, !rel.isEmpty {
            return rel
        }
        return app.bundleIdentifier
    }

    private func subjectForKey(_ key: String) -> PassthroughSubject<LCAppSizeSnapshot?, Never> {
        if let existing = subjects[key] {
            return existing
        }
        let created = PassthroughSubject<LCAppSizeSnapshot?, Never>()
        subjects[key] = created
        return created
    }

    private func registerTrackedApp(_ app: LCAppModel, for key: String) {
        trackedApps[key] = WeakAppBox(app)
        for container in app.uiContainers where !container.folderName.isEmpty {
            containerToKeys[container.folderName, default: []].insert(key)
        }
    }

    private func applyScanResult(key: String, generation: UInt64, snapshot: LCAppSizeSnapshot) {
        guard generations[key, default: 0] == generation else {
            return
        }
        snapshots[key] = snapshot
        staleKeys.remove(key)
        dirtyBundleKeys.remove(key)
        preservedBundles.removeValue(forKey: key)

        for folderName in snapshot.dataBytesByContainer.keys where !folderName.isEmpty {
            containerToKeys[folderName, default: []].insert(key)
        }

        subjects[key]?.send(snapshot)
        schedulePersist()
    }

    private func hydrateFromDisk() {
        guard let url = Self.cacheFileURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: LCAppSizeSnapshot].self, from: data) else {
            return
        }
        snapshots = decoded
        for (key, snap) in decoded {
            for folderName in snap.dataBytesByContainer.keys where !folderName.isEmpty {
                containerToKeys[folderName, default: []].insert(key)
            }
        }
    }

    private func schedulePersist() {
        persistTask?.cancel()
        let payload = snapshots
        guard let targetURL = Self.cacheFileURL else { return }

        persistTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await Task.detached(priority: .utility) {
                do {
                    let fm = FileManager.default
                    let parent = targetURL.deletingLastPathComponent()
                    if !fm.fileExists(atPath: parent.path) {
                        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                    }
                    let data = try JSONEncoder().encode(payload)
                    try data.write(to: targetURL, options: [.atomic])
                } catch {
                    // Best-effort cache persistence; ignore write errors.
                }
            }.value
        }
    }
}
