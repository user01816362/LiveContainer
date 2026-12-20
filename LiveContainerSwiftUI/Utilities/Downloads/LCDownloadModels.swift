//
//  LCDownloadModels.swift
//  LiveContainerSwiftUI
//
//  Download queue models, isolated progress store, background task guard, and pre-install request.
//

import Foundation
import Observation
import os
import UIKit

public enum LCDownloadKind: Codable, Hashable, Sendable {
    case ipa(
        sourceURL: String?,
        version: String?,
        buildVersion: String?,
        targetAppBundleId: String?,
        ignoreUpdateKeyAfterInstall: String? = nil
    )
    case module(destinationFolderPath: String)

    private enum CodingKeys: String, CodingKey {
        case ipa
        case module
        case tweak
    }

    private enum IPACodingKeys: String, CodingKey {
        case sourceURL
        case version
        case buildVersion
        case targetAppBundleId
        case ignoreUpdateKeyAfterInstall
    }

    private enum ModuleCodingKeys: String, CodingKey {
        case destinationFolderPath
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.ipa) {
            let nested = try container.nestedContainer(keyedBy: IPACodingKeys.self, forKey: .ipa)
            self = .ipa(
                sourceURL: try nested.decodeIfPresent(String.self, forKey: .sourceURL),
                version: try nested.decodeIfPresent(String.self, forKey: .version),
                buildVersion: try nested.decodeIfPresent(String.self, forKey: .buildVersion),
                targetAppBundleId: try nested.decodeIfPresent(String.self, forKey: .targetAppBundleId),
                ignoreUpdateKeyAfterInstall: try nested.decodeIfPresent(String.self, forKey: .ignoreUpdateKeyAfterInstall)
            )
        } else if container.contains(.module) {
            let nested = try container.nestedContainer(keyedBy: ModuleCodingKeys.self, forKey: .module)
            self = .module(
                destinationFolderPath: try nested.decode(String.self, forKey: .destinationFolderPath)
            )
        } else if container.contains(.tweak) {
            let nested = try container.nestedContainer(keyedBy: ModuleCodingKeys.self, forKey: .tweak)
            self = .module(
                destinationFolderPath: try nested.decode(String.self, forKey: .destinationFolderPath)
            )
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unknown LCDownloadKind case")
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .ipa(sourceURL, version, buildVersion, targetAppBundleId, ignoreUpdateKeyAfterInstall):
            var nested = container.nestedContainer(keyedBy: IPACodingKeys.self, forKey: .ipa)
            try nested.encodeIfPresent(sourceURL, forKey: .sourceURL)
            try nested.encodeIfPresent(version, forKey: .version)
            try nested.encodeIfPresent(buildVersion, forKey: .buildVersion)
            try nested.encodeIfPresent(targetAppBundleId, forKey: .targetAppBundleId)
            try nested.encodeIfPresent(ignoreUpdateKeyAfterInstall, forKey: .ignoreUpdateKeyAfterInstall)
        case let .module(destinationFolderPath):
            var nested = container.nestedContainer(keyedBy: ModuleCodingKeys.self, forKey: .module)
            try nested.encode(destinationFolderPath, forKey: .destinationFolderPath)
        }
    }
}

public struct LCDownloadTaskItem: Identifiable, Codable, Hashable, Sendable {
    public enum State: Codable, Hashable, Sendable {
        case queued
        case downloading
        case paused
        case installing(String)
        case completed
        case failed(String)

        var isActive: Bool {
            switch self {
            case .queued, .downloading, .installing:
                return true
            case .paused, .completed, .failed:
                return false
            }
        }

        var isFinished: Bool {
            switch self {
            case .completed, .failed:
                return true
            case .queued, .downloading, .paused, .installing:
                return false
            }
        }

        var isInstalling: Bool {
            if case .installing = self { return true }
            return false
        }

        var failedMessage: String? {
            if case .failed(let message) = self { return message }
            return nil
        }
    }

    public let id: UUID
    public let url: URL
    public var displayName: String
    public var iconURL: URL?
    public var kind: LCDownloadKind
    public var state: State
    public var progress: Double
    public var receivedBytes: Int64
    public var totalBytes: Int64
    public var taskIdentifier: Int?
    public let createdAt: Date

    var targetBundleId: String? {
        if case let .ipa(_, _, _, targetId, _) = kind {
            return targetId
        }
        return nil
    }

    var targetVersion: String? {
        if case let .ipa(_, version, _, _, _) = kind {
            return version
        }
        return nil
    }

    var statusText: String {
        switch state {
        case .queued:
            return "Queued"
        case .downloading:
            if totalBytes > 0 {
                return "\(ByteCountFormatter.string(fromByteCount: receivedBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))"
            } else if receivedBytes > 0 {
                return ByteCountFormatter.string(fromByteCount: receivedBytes, countStyle: .file)
            }
            return "lc.download.downloading".loc
        case .paused:
            if totalBytes > 0 {
                return "Paused · \(ByteCountFormatter.string(fromByteCount: receivedBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))"
            }
            return "Paused"
        case .installing(let phase):
            return phase
        case .completed:
            return "Installed"
        case .failed(let message):
            return message
        }
    }
}

public struct LCAppInstallOutcome: Sendable {
    let installedApp: LCAppModel?
    let warningMessage: String?
}

/// High-frequency download/install progress isolated from `LCDownloadManager`'s `@Published` queue
/// so byte ticks never invalidate root SwiftUI view trees.
@MainActor
@Observable
public final class LCDownloadProgressStore {
    @MainActor
    @Observable
    final class Entry {
        var progress: Double = 0
        var detail: String = ""
        var speedText: String = ""
    }

    @ObservationIgnored
    private var entries: [UUID: Entry] = [:]

    public nonisolated init() {}

    private func entry(for id: UUID) -> Entry {
        if let existing = entries[id] {
            return existing
        }
        let created = Entry()
        entries[id] = created
        return created
    }

    public func progress(for id: UUID) -> Double {
        entry(for: id).progress
    }

    public func detail(for id: UUID) -> String {
        entry(for: id).detail
    }

    public func speedText(for id: UUID) -> String {
        entry(for: id).speedText
    }

    func update(id: UUID, progress: Double, detail: String, speedText: String) {
        let clamped = min(max(progress, 0), 1)
        let target = entry(for: id)
        target.progress = clamped
        target.detail = detail
        target.speedText = speedText
    }

    func updateStage(id: UUID, progress: Double, detail: String) {
        let clamped = min(max(progress, 0), 1)
        let target = entry(for: id)
        target.progress = clamped
        target.detail = detail
        target.speedText = ""
    }

    func clear(id: UUID) {
        if let removed = entries.removeValue(forKey: id) {
            removed.progress = 0
            removed.detail = ""
            removed.speedText = ""
        }
    }

    func prune(keeping validIds: Set<UUID>) {
        for key in Array(entries.keys) where !validIds.contains(key) {
            entries.removeValue(forKey: key)
        }
    }
}

/// Thread-safe RAII wrapper ensuring `beginBackgroundTask` always supplies an `expirationHandler`
/// and `endBackgroundTask` is called at most once.
final class LCBackgroundTaskGuard: @unchecked Sendable {
    private struct State {
        var taskId: UIBackgroundTaskIdentifier = .invalid
        var didEnd = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    @MainActor
    init(name: String, onExpire: (@Sendable () -> Void)? = nil) {
        let id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            onExpire?()
            self?.end()
        }
        let shouldEndImmediately = state.withLock { s -> Bool in
            if s.didEnd {
                return true
            }
            s.taskId = id
            return false
        }
        if shouldEndImmediately && id != .invalid {
            UIApplication.shared.endBackgroundTask(id)
        }
    }

    func end() {
        let idToEnd = state.withLock { s -> UIBackgroundTaskIdentifier in
            guard !s.didEnd else { return .invalid }
            s.didEnd = true
            let id = s.taskId
            s.taskId = .invalid
            return id
        }
        guard idToEnd != .invalid else { return }
        Task { @MainActor in
            UIApplication.shared.endBackgroundTask(idToEnd)
        }
    }
}

final class LCPendingDownloadPreInstallRequest: Identifiable, @unchecked Sendable {
    let id = UUID()
    let downloadItemId: UUID
    let session: LCPackageStagingSession
    let originalBundleId: String?
    let sourceURL: String?
    let sourceVersion: String?
    let sourceBuildVersion: String?
    let targetRelPath: String?
    let ignoreUpdateKeyAfterInstall: String?
    let chooseAppToReplace: (@MainActor ([AppReplaceOption]) async -> AppReplaceOption?)?

    init(
        downloadItemId: UUID,
        session: LCPackageStagingSession,
        originalBundleId: String?,
        sourceURL: String?,
        sourceVersion: String?,
        sourceBuildVersion: String?,
        targetRelPath: String?,
        ignoreUpdateKeyAfterInstall: String?,
        chooseAppToReplace: (@MainActor ([AppReplaceOption]) async -> AppReplaceOption?)? = nil
    ) {
        self.downloadItemId = downloadItemId
        self.session = session
        self.originalBundleId = originalBundleId
        self.sourceURL = sourceURL
        self.sourceVersion = sourceVersion
        self.sourceBuildVersion = sourceBuildVersion
        self.targetRelPath = targetRelPath
        self.ignoreUpdateKeyAfterInstall = ignoreUpdateKeyAfterInstall
        self.chooseAppToReplace = chooseAppToReplace
    }
}
