//
//  LCAgentSessionManager+BackgroundAndPersistence.swift
//  LiveContainerSwiftUI
//
//  Debounced disk persistence actor, iOS 26/27 BGContinuedProcessingTask lifecycle, and local notifications.
//

import Foundation

#if canImport(BackgroundTasks)
import BackgroundTasks
#endif

#if canImport(UserNotifications)
import UserNotifications
#endif

#if canImport(UIKit)
import UIKit
#endif

/// Dedicated background serial actor for debounced thread persistence and atomic disk I/O.
actor LCAgentDiskPersistenceActor {
    private var pendingThreads: [UUID: LCAgentSessionThread] = [:]
    private var pendingSummaries: [LCAgentSessionSummary]? = nil
    private var debounceTask: Task<Void, Never>? = nil

    private static let debounceNanoseconds: UInt64 = 250_000_000 // ~250 ms

    func enqueueThread(
        _ thread: LCAgentSessionThread,
        summaries: [LCAgentSessionSummary],
        immediate: Bool
    ) {
        pendingThreads[thread.id] = thread
        pendingSummaries = summaries

        if immediate {
            debounceTask?.cancel()
            debounceTask = nil
            writePendingNow()
        } else {
            debounceTask?.cancel()
            debounceTask = Task {
                try? await Task.sleep(nanoseconds: Self.debounceNanoseconds)
                guard !Task.isCancelled else { return }
                self.flushFromDebounceTimer()
            }
        }
    }

    func saveSummaries(_ summaries: [LCAgentSessionSummary]) {
        pendingSummaries = summaries
        LCAgentSessionManager.saveSessionSummariesToDisk(summaries)
        pendingSummaries = nil
    }

    func saveConfig(_ config: LCAgentProviderConfig) {
        LCAgentSessionManager.saveConfigToDisk(config)
    }

    func saveModelCatalogCache(_ cache: [String: LCAgentCachedModelCatalogEntry]) {
        LCAgentSessionManager.saveModelCatalogCacheToDisk(cache)
    }

    func deleteThreadFile(id: UUID) {
        pendingThreads.removeValue(forKey: id)
        let url = LCAgentSessionManager.threadFileURL(for: id)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
        }
    }

    func loadThread(id: UUID) -> LCAgentSessionThread? {
        if let pending = pendingThreads[id] {
            return pending
        }
        return LCAgentSessionManager.loadThreadFromDisk(id: id)
    }

    func renameStoredSession(id: UUID, title: String, updatedAt: Date) -> LCAgentSessionSummary? {
        if var pending = pendingThreads[id] {
            pending.title = title
            pending.updatedAt = updatedAt
            pendingThreads[id] = pending
            LCAgentSessionManager.saveThreadToDisk(pending)
            pendingThreads.removeValue(forKey: id)
            return pending.summary
        }
        if var loaded = LCAgentSessionManager.loadThreadFromDisk(id: id) {
            loaded.title = title
            loaded.updatedAt = updatedAt
            LCAgentSessionManager.saveThreadToDisk(loaded)
            return loaded.summary
        }
        return nil
    }

    func flushNow() {
        debounceTask?.cancel()
        debounceTask = nil
        writePendingNow()
    }

    private func flushFromDebounceTimer() {
        debounceTask = nil
        writePendingNow()
    }

    private func writePendingNow() {
        if !pendingThreads.isEmpty {
            let threads = pendingThreads
            pendingThreads.removeAll(keepingCapacity: true)
            for thread in threads.values {
                LCAgentSessionManager.saveThreadToDisk(thread)
            }
        }
        if let summaries = pendingSummaries {
            pendingSummaries = nil
            LCAgentSessionManager.saveSessionSummariesToDisk(summaries)
        }
    }
}

extension LCAgentSessionManager {
    // MARK: - Storage Paths

    nonisolated private static var agentDataRootURL: URL {
        LCPath.agentDataPath
    }

    nonisolated private static var configFileURL: URL {
        agentDataRootURL.appendingPathComponent("config.json")
    }

    nonisolated private static var modelCatalogCacheFileURL: URL {
        agentDataRootURL.appendingPathComponent("model-catalog-cache.json")
    }

    nonisolated static var sessionsDirectoryURL: URL {
        agentDataRootURL.appendingPathComponent("sessions", isDirectory: true)
    }

    nonisolated private static var sessionsIndexFileURL: URL {
        sessionsDirectoryURL.appendingPathComponent("index.json")
    }

    // MARK: - iOS 26/27 BGContinuedProcessingTask & Local Notifications

    func beginContinuedProcessingTaskIfPermitted() async {
        #if os(iOS) && canImport(BackgroundTasks)
        guard let taskId = Self.resolveContinuedTaskIdentifier() else {
            backgroundExecutionNote = "Keep LiveContainer open while the agent runs."
            return
        }

        // BGTaskScheduler crashes if the same identifier is registered more than once.
        if registeredBGTaskIdentifier != taskId {
            let registered = BGTaskScheduler.shared.register(
                forTaskWithIdentifier: taskId,
                using: .main
            ) { [weak self] task in
                MainActor.assumeIsolated {
                    guard let continuedTask = task as? BGContinuedProcessingTask else {
                        task.setTaskCompleted(success: false)
                        return
                    }
                    self?.attachContinuedProcessingTask(continuedTask)
                }
            }
            guard registered else {
                backgroundExecutionNote = "Keep LiveContainer open while the agent runs."
                return
            }
            registeredBGTaskIdentifier = taskId
        }

        let initialSubtitle = phaseText.isEmpty ? "Running agent…" : phaseText
        do {
            try await Self.submitContinuedProcessingOffMain(
                identifier: taskId,
                title: "LiveContainer Agent",
                subtitle: initialSubtitle
            )
            submittedBGTaskIdentifier = taskId
            backgroundExecutionNote = nil
        } catch {
            // Sideloaders that do not rewrite BGTaskSchedulerPermittedIdentifiers will trigger
            // BGTaskSchedulerErrorCodeNotPermitted here; degrade gracefully with a clear notice.
            backgroundExecutionNote = "Keep LiveContainer open while the agent runs."
        }
        #endif
    }

    #if os(iOS) && canImport(BackgroundTasks)
    private nonisolated static func submitContinuedProcessingOffMain(
        identifier: String,
        title: String,
        subtitle: String
    ) async throws {
        try await Task.detached(priority: .utility) {
            let request = BGContinuedProcessingTaskRequest(
                identifier: identifier,
                title: title,
                subtitle: subtitle
            )
            request.strategy = .fail
            try await BGTaskScheduler.shared.submitTaskRequest(request)
        }.value
    }

    private func attachContinuedProcessingTask(_ task: BGContinuedProcessingTask) {
        if !isRunning {
            task.setTaskCompleted(success: true)
            return
        }

        activeContinuedTask = task
        lastPublishedBGSubtitle = ""
        task.progress.totalUnitCount = 100
        task.progress.completedUnitCount = 1
        let initialSub = detailText.isEmpty ? phaseText : "\(phaseText) — \(detailText)"
        updateContinuedTaskPresentation(title: "LiveContainer Agent", subtitle: initialSub)

        task.expirationHandler = { [weak self] in
            guard let self else { return }
            _ = Task { @MainActor in
                self.handleContinuedProcessingExpired()
            }
        }

        bgProgressTickerTask?.cancel()
        bgProgressTickerTask = Task { @MainActor [weak self] in
            var ticks: Int64 = 1
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self, self.isRunning, let activeTask = self.activeContinuedTask else {
                    break
                }
                ticks = min(ticks + 5, 95)
                activeTask.progress.completedUnitCount = ticks
                let sub = self.detailText.isEmpty ? self.phaseText : "\(self.phaseText) — \(self.detailText)"
                self.updateContinuedTaskPresentation(title: "LiveContainer Agent", subtitle: sub)
            }
        }
    }

    private func handleContinuedProcessingExpired() {
        bgProgressTickerTask?.cancel()
        bgProgressTickerTask = nil
        lastPublishedBGSubtitle = ""
        if let task = activeContinuedTask {
            activeContinuedTask = nil
            task.setTaskCompleted(success: false)
        }
        if isRunning {
            backgroundExecutionNote = "Background execution window expired. Open LiveContainer to continue."
            persistCurrentThread(saveEvenIfEmpty: false, immediate: true)
            postLocalNotificationIfBackgrounded(
                title: "LiveContainer Agent Paused",
                body: "Background time expired. Reopen LiveContainer to resume your session."
            )
        }
    }

    private static func resolveContinuedTaskIdentifier() -> String? {
        guard let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] else {
            return nil
        }
        let bundleId = (Bundle.main.bundleIdentifier ?? "").lowercased()
        for entry in permitted where entry.hasSuffix(".*") {
            let prefix = String(entry.dropLast(2))
            if !bundleId.isEmpty && prefix.lowercased().hasPrefix(bundleId) {
                return "\(prefix).agent-run"
            }
        }
        if let firstWildcard = permitted.first(where: { $0.hasSuffix(".*") }) {
            let prefix = String(firstWildcard.dropLast(2))
            return "\(prefix).agent-run"
        }
        return nil
    }
    #endif

    func updateContinuedTaskPresentation(title: String, subtitle: String) {
        #if os(iOS) && canImport(BackgroundTasks)
        guard let activeTask = activeContinuedTask else { return }
        guard subtitle != lastPublishedBGSubtitle else { return }
        lastPublishedBGSubtitle = subtitle
        activeTask.updateTitle(title, subtitle: subtitle)
        #endif
    }

    func finishContinuedProcessingTask(success: Bool) {
        #if os(iOS) && canImport(BackgroundTasks)
        bgProgressTickerTask?.cancel()
        bgProgressTickerTask = nil
        lastPublishedBGSubtitle = ""
        if let task = activeContinuedTask {
            activeContinuedTask = nil
            if success {
                task.progress.completedUnitCount = task.progress.totalUnitCount
            }
            task.setTaskCompleted(success: success)
        }
        if let submittedId = submittedBGTaskIdentifier {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: submittedId)
            submittedBGTaskIdentifier = nil
        }
        #endif
    }

    func postLocalNotificationIfBackgrounded(title: String, body: String) {
        #if os(iOS) && canImport(UIKit) && canImport(UserNotifications)
        guard UIApplication.shared.applicationState != .active else { return }
        let notifTitle = title
        let notifBody = body
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            var allowed = settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional
                || settings.authorizationStatus == .ephemeral
            if settings.authorizationStatus == .notDetermined {
                allowed = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            }
            guard allowed else { return }

            let content = UNMutableNotificationContent()
            content.title = notifTitle
            content.body = notifBody
            content.sound = .default

            let request = UNNotificationRequest(
                identifier: "lc.agent.\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            try? await center.add(request)
        }
        #endif
    }

    // MARK: - Disk Persistence

    func persistCurrentThread(saveEvenIfEmpty: Bool, immediate: Bool = false) {
        guard !isIncognito else { return }
        guard saveEvenIfEmpty || !currentThread.messages.isEmpty else { return }

        let threadSnapshot = currentThread
        let summary = threadSnapshot.summary
        var updated = sessions
        updated.removeAll { $0.id == summary.id }
        updated.insert(summary, at: 0)
        updated.sort { $0.updatedAt > $1.updatedAt }
        sessions = updated

        let summariesSnapshot = updated
        let persistence = persistenceActor
        Task {
            await persistence.enqueueThread(
                threadSnapshot,
                summaries: summariesSnapshot,
                immediate: immediate
            )
        }
    }

    nonisolated fileprivate static func threadFileURL(for id: UUID) -> URL {
        sessionsDirectoryURL.appendingPathComponent("\(id.uuidString).json")
    }

    nonisolated private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    nonisolated private static func makeCompactEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    nonisolated private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    nonisolated static func loadConfigFromDisk() -> LCAgentProviderConfig {
        guard let data = try? Data(contentsOf: configFileURL) else {
            return LCAgentProviderConfig()
        }
        if let decoded = try? makeDecoder().decode(LCAgentProviderConfig.self, from: data) {
            return decoded
        }
        return (try? JSONDecoder().decode(LCAgentProviderConfig.self, from: data)) ?? LCAgentProviderConfig()
    }

    nonisolated fileprivate static func saveConfigToDisk(_ config: LCAgentProviderConfig) {
        let fm = FileManager.default
        try? fm.createDirectory(at: agentDataRootURL, withIntermediateDirectories: true)
        if let data = try? makeEncoder().encode(config) {
            try? data.write(to: configFileURL, options: .atomic)
        }
    }

    nonisolated static func loadModelCatalogCacheFromDisk() -> [String: LCAgentCachedModelCatalogEntry] {
        guard let data = try? Data(contentsOf: modelCatalogCacheFileURL) else {
            return [:]
        }
        if let decoded = try? makeDecoder().decode([String: LCAgentCachedModelCatalogEntry].self, from: data) {
            return decoded
        }
        return (try? JSONDecoder().decode([String: LCAgentCachedModelCatalogEntry].self, from: data)) ?? [:]
    }

    nonisolated fileprivate static func saveModelCatalogCacheToDisk(_ cache: [String: LCAgentCachedModelCatalogEntry]) {
        let fm = FileManager.default
        try? fm.createDirectory(at: agentDataRootURL, withIntermediateDirectories: true)
        if let data = try? makeCompactEncoder().encode(cache) {
            try? data.write(to: modelCatalogCacheFileURL, options: .atomic)
        }
    }

    nonisolated static func loadSessionSummariesFromDisk() -> [LCAgentSessionSummary] {
        let fm = FileManager.default
        if let data = try? Data(contentsOf: sessionsIndexFileURL) {
            if let decoded = try? makeDecoder().decode([LCAgentSessionSummary].self, from: data) {
                return decoded.sorted { $0.updatedAt > $1.updatedAt }
            }
            if let fallback = try? JSONDecoder().decode([LCAgentSessionSummary].self, from: data) {
                return fallback.sorted { $0.updatedAt > $1.updatedAt }
            }
        }

        // Rebuild index from session JSON files if index.json is missing.
        guard let files = try? fm.contentsOfDirectory(
            at: sessionsDirectoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var rebuilt: [LCAgentSessionSummary] = []
        for url in files where url.pathExtension == "json" && url.lastPathComponent != "index.json" {
            if let data = try? Data(contentsOf: url),
               let thread = (try? makeDecoder().decode(LCAgentSessionThread.self, from: data))
                ?? (try? JSONDecoder().decode(LCAgentSessionThread.self, from: data)) {
                rebuilt.append(thread.summary)
            }
        }
        rebuilt.sort { $0.updatedAt > $1.updatedAt }
        if !rebuilt.isEmpty {
            saveSessionSummariesToDisk(rebuilt)
        }
        return rebuilt
    }

    nonisolated fileprivate static func saveSessionSummariesToDisk(_ summaries: [LCAgentSessionSummary]) {
        let fm = FileManager.default
        try? fm.createDirectory(at: sessionsDirectoryURL, withIntermediateDirectories: true)
        if let data = try? makeCompactEncoder().encode(summaries) {
            try? data.write(to: sessionsIndexFileURL, options: .atomic)
        }
    }

    nonisolated static func loadThreadFromDisk(id: UUID) -> LCAgentSessionThread? {
        let url = threadFileURL(for: id)
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let decoded = try? makeDecoder().decode(LCAgentSessionThread.self, from: data) {
            return decoded
        }
        return try? JSONDecoder().decode(LCAgentSessionThread.self, from: data)
    }

    nonisolated fileprivate static func saveThreadToDisk(_ thread: LCAgentSessionThread) {
        let fm = FileManager.default
        try? fm.createDirectory(at: sessionsDirectoryURL, withIntermediateDirectories: true)
        if let data = try? makeCompactEncoder().encode(thread) {
            try? data.write(to: threadFileURL(for: thread.id), options: .atomic)
        }
    }
}
