//
//  LCSDKManager.swift
//  LiveContainerSwiftUI
//
//  Multi-SDK manager and legal Xcode SDK importer for LiveContainer Studio.
//  Handles importing user-supplied iPhoneOS `.sdk.zip` archives and uncompressed
//  `.sdk` folders, validating `SDKSettings` + `usr/lib/libSystem.tbd`,
//  normalizing iOS 27.2+ `.tbd` files for arm64 linking via `LCTBDTransformer`,
//  managing per-SDK module caches, and resolving deployment targets.
//

import CryptoKit
import Foundation
import Observation

@MainActor
@Observable
final class LCSDKManager {
    static let shared = LCSDKManager()

    // MARK: - Observed Public State

    private(set) var installedSDKs: [LCInstalledSDK] = []

    var defaultSDKVersion: String {
        didSet {
            let trimmed = defaultSDKVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                UserDefaults.standard.set(trimmed, forKey: Self.defaultSDKVersionKey)
            }
        }
    }

    private(set) var isImporting = false
    private(set) var importStatus = ""
    private(set) var importProgress: Double = 0
    private(set) var isDownloadPaused: Bool = false
    private(set) var activeDownloadURL: String? = nil
    var lastError: String?

    /// Concise shell script users can run on a Mac with Xcode 27 installed to
    /// package a compact, legal `iPhoneOS27.x.sdk.zip` directly from their own
    /// Xcode installation for AirDrop / Files import into LiveContainer Studio.
    var macSliceScript: String {
        """
        SDK=$(xcrun --sdk iphoneos --show-sdk-path)
        VER=$(xcrun --sdk iphoneos --show-sdk-version)
        OUT="$HOME/Desktop/iPhoneOS${VER}.sdk.zip"
        (cd "$(dirname "$SDK")" && zip -ry9 "$OUT" "$(basename "$SDK")" \\
          -x "*.DS_Store" "*.docc/*" "*.doccarchive/*" "*.car" "*.png" "*.pdf")
        echo "Packaged $OUT — AirDrop to iPhone and import in LiveContainer Studio."
        """
    }

    // MARK: - Constants

    nonisolated static let defaultOnlineSDKRepos: [String] = ["theos/sdks", "xybp888/iOS-SDKs"]

    @ObservationIgnored private static let defaultSDKVersionKey = "LCStudio.DefaultSDKVersion"
    @ObservationIgnored private static let fallbackDeploymentTargets = ["16.0", "17.0", "18.0", "26.0", "27.0"]
    @ObservationIgnored private var currentImportCancelHandler: (@Sendable () -> Void)?
    @ObservationIgnored private var activeDownloadController: LCSDKDownloadController?

    // MARK: - Initialization

    private init() {
        let scanned = LCSDKImportPipeline.scanInstalledSDKs(at: LCPath.studioSDKsPath)
        self.installedSDKs = scanned

        let saved = UserDefaults.standard.string(forKey: Self.defaultSDKVersionKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let saved, !saved.isEmpty {
            self.defaultSDKVersion = saved
        } else {
            self.defaultSDKVersion = scanned.first?.version ?? "27.2"
        }
    }

    // MARK: - Catalog & Resolution

    func reloadSDKs() {
        let scanned = LCSDKImportPipeline.scanInstalledSDKs(at: LCPath.studioSDKsPath)
        installedSDKs = scanned

        let trimmedDefault = defaultSDKVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedDefault.isEmpty {
            defaultSDKVersion = scanned.first?.version ?? "27.2"
        }
    }

    func setDefaultSDK(_ version: String) {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        defaultSDKVersion = trimmed
    }

    func moduleCacheURL(for version: String) -> URL {
        let sanitized = LCSDKImportPipeline.sanitizeVersionToken(version)
        return LCPath.studioModuleCachePath.appendingPathComponent(
            "ModuleCache-iphoneos-\(sanitized)",
            isDirectory: true
        )
    }

    func resolveSDK(version: String?) -> LCInstalledSDK? {
        if let requested = version?.trimmingCharacters(in: .whitespacesAndNewlines),
           !requested.isEmpty,
           let exactMatch = installedSDKs.first(where: { $0.version == requested }) {
            return exactMatch
        }

        let currentDefault = defaultSDKVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if !currentDefault.isEmpty,
           let defaultMatch = installedSDKs.first(where: { $0.version == currentDefault }) {
            return defaultMatch
        }

        return installedSDKs.first
    }

    nonisolated static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        LCSDKImportPipeline.compareVersions(lhs, rhs)
    }

    func validDeploymentTargets(for version: String?) -> [String] {
        let trimmed = version?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requested = (trimmed?.isEmpty == false) ? trimmed : nil

        let rawTargets: [String]
        if let requested {
            if let installed = installedSDKs.first(where: { $0.version == requested }),
               !installed.validDeploymentTargets.isEmpty {
                rawTargets = installed.validDeploymentTargets
            } else if let catalogEntry = LCSDKCatalogEntry.builtInCatalog.first(where: { $0.version == requested }),
                      !catalogEntry.validDeploymentTargets.isEmpty {
                rawTargets = catalogEntry.validDeploymentTargets
            } else if let resolved = resolveSDK(version: requested),
                      !resolved.validDeploymentTargets.isEmpty {
                rawTargets = resolved.validDeploymentTargets
            } else {
                rawTargets = Self.fallbackDeploymentTargets
            }
        } else if let resolved = resolveSDK(version: nil),
                  !resolved.validDeploymentTargets.isEmpty {
            rawTargets = resolved.validDeploymentTargets
        } else if let catalogEntry = LCSDKCatalogEntry.builtInCatalog.first(where: { $0.version == defaultSDKVersion }),
                  !catalogEntry.validDeploymentTargets.isEmpty {
            rawTargets = catalogEntry.validDeploymentTargets
        } else {
            rawTargets = Self.fallbackDeploymentTargets
        }

        let effectiveMax = requested
            ?? resolveSDK(version: nil)?.version
            ?? defaultSDKVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !effectiveMax.isEmpty else {
            return rawTargets
        }

        let filtered = rawTargets.filter { target in
            LCSDKImportPipeline.compareVersions(target, effectiveMax) != .orderedDescending
        }
        return filtered.isEmpty ? [effectiveMax] : filtered
    }

    func projectsUsingSDK(version: String) -> [LCStudioProjectInfo] {
        let target = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return [] }
        return LCStudioProjectStore.listProjects().filter { project in
            let settings = LCStudioBuildManager.shared.loadSettings(for: project.id)
            let configured = settings.sdkVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            if !configured.isEmpty {
                return configured == target
            }
            return project.sdkVersion.trimmingCharacters(in: .whitespacesAndNewlines) == target
        }
    }

    func affectedProjectNames(for version: String) -> [String] {
        projectsUsingSDK(version: version).map(\.name)
    }

    // MARK: - Online SDK Discovery, Verification & Repair

    func searchOnlineSDKs(
        query: String? = nil,
        repo: String? = nil
    ) async throws -> [LCSDKRemoteCandidate] {
        let repos: [String]
        if let rawRepo = repo?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRepo.isEmpty {
            let normalized = try LCSDKImportPipeline.normalizeGitHubRepo(rawRepo)
            repos = [normalized]
        } else {
            repos = Self.defaultOnlineSDKRepos
        }

        return try await LCSDKImportPipeline.searchOnlineSDKs(query: query, repos: repos)
    }

    func verifySDK(version: String) -> LCSDKVerificationReport {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return LCSDKVerificationReport(
                version: "",
                rootPath: "",
                isValid: false,
                hasSDKSettings: false,
                hasLibSystemTBD: false,
                hasSwiftStdlib: false,
                hasUIKitFramework: false,
                hasSwiftUIFramework: false,
                tbdNormalizedForArm64: false,
                tbdFilesChecked: 0,
                tbdFilesNeedingArm64: 0,
                diskBytes: 0,
                issues: ["Empty SDK version."],
                summary: "Cannot verify SDK: empty version specified."
            )
        }

        let targetURL: URL
        if let installed = installedSDKs.first(where: { $0.version == trimmed }) {
            targetURL = installed.rootURL
        } else {
            targetURL = LCPath.studioSDKsPath.appendingPathComponent(
                "iphoneos-\(LCSDKImportPipeline.sanitizeVersionToken(trimmed))",
                isDirectory: true
            )
        }

        return LCSDKImportPipeline.verifySDK(version: trimmed, rootURL: targetURL)
    }

    func repairSDK(version: String) async throws -> LCSDKVerificationReport {
        guard !LCStudioBuildManager.shared.isBuilding else {
            throw LCSDKOperationError.buildInProgress(action: "repair")
        }
        guard !isImporting else {
            throw LCSDKManagerError.extractionFailed("Cannot repair an SDK while an import or download is in progress.")
        }

        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LCSDKManagerError.notFound("Empty SDK version.")
        }

        let existing = installedSDKs.first(where: { $0.version == trimmed })
        let targetURL: URL
        if let existing {
            targetURL = existing.rootURL
        } else {
            let candidate = LCPath.studioSDKsPath.appendingPathComponent(
                "iphoneos-\(LCSDKImportPipeline.sanitizeVersionToken(trimmed))",
                isDirectory: true
            )
            guard FileManager.default.fileExists(atPath: candidate.path) else {
                throw LCSDKManagerError.notFound("iOS \(trimmed) SDK is not installed.")
            }
            targetURL = candidate
        }

        let repairedVersion = try await Task.detached(priority: .userInitiated) {
            try LCSDKImportPipeline.repairSDK(at: targetURL, existingSDK: existing, fallbackVersion: trimmed)
        }.value

        reloadSDKs()
        return verifySDK(version: repairedVersion)
    }

    func cancelImport() {
        isDownloadPaused = false
        activeDownloadController?.cancel()
        currentImportCancelHandler?()
    }

    func pauseDownload() {
        guard isImporting, let controller = activeDownloadController, !isDownloadPaused else { return }
        isDownloadPaused = true
        importStatus = "Download paused"
        controller.pause()
    }

    func resumeDownload() {
        guard isImporting, let controller = activeDownloadController, isDownloadPaused else { return }
        isDownloadPaused = false
        importStatus = "Resuming SDK download…"
        controller.resume()
    }

    // MARK: - HTTPS SDK Download (Archive & Range-Index Manifest) + Export

    func downloadSDK(
        from url: URL,
        expectedSHA256: String? = nil,
        progressHandler: (@MainActor @Sendable (Double, String) -> Void)? = nil
    ) async throws -> LCInstalledSDK {
        guard !isImporting else {
            throw LCSDKManagerError.extractionFailed("Another SDK import or download is already in progress.")
        }

        let validatedURL: URL
        do {
            validatedURL = try LCAgentEndpointValidator.validate(url.absoluteString)
        } catch {
            throw LCSDKManagerError.networkError(error.localizedDescription)
        }

        isImporting = true
        isDownloadPaused = false
        activeDownloadURL = validatedURL.absoluteString
        importStatus = "Connecting to \(validatedURL.host ?? validatedURL.lastPathComponent)…"
        importProgress = 0.01
        lastError = nil
        progressHandler?(0.01, importStatus)

        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LCSDKDownload-\(UUID().uuidString)",
            isDirectory: true
        )
        let downloadedFileURL = workDir.appendingPathComponent(
            validatedURL.lastPathComponent.isEmpty ? "sdk-download.bin" : validatedURL.lastPathComponent
        )
        let progressBox = LCSDKProgressBox()

        defer {
            isImporting = false
            isDownloadPaused = false
            activeDownloadURL = nil
            activeDownloadController = nil
            currentImportCancelHandler = nil
            try? FileManager.default.removeItem(at: workDir)
        }

        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

            let controller = LCSDKDownloadController(
                url: validatedURL,
                destinationURL: downloadedFileURL,
                onProgress: { [weak self] fraction, written, expected in
                    Task { @MainActor [weak self] in
                        guard let self, self.isImporting, !self.isDownloadPaused else { return }
                        let mapped = 0.02 + max(0, min(1, fraction)) * 0.48
                        let writtenMB = Double(written) / Double(1024 * 1024)
                        let status: String
                        if expected > 0 {
                            let expectedMB = Double(expected) / Double(1024 * 1024)
                            status = String(format: "Downloading SDK… %.1f / %.1f MB", writtenMB, expectedMB)
                        } else {
                            status = String(format: "Downloading SDK… %.1f MB", writtenMB)
                        }
                        self.importProgress = mapped
                        self.importStatus = status
                        progressHandler?(mapped, status)
                    }
                }
            )
            activeDownloadController = controller
            currentImportCancelHandler = {
                progressBox.cancel()
                controller.cancel()
            }

            let localFileURL = try await withTaskCancellationHandler {
                try await controller.start()
            } onCancel: {
                controller.cancel()
            }
            activeDownloadController = nil
            isDownloadPaused = false

            try Task.checkCancellation()

            // Optional streaming SHA-256 verification.
            if let expected = expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !expected.isEmpty {
                importProgress = 0.52
                importStatus = "Verifying SHA-256 checksum…"
                progressHandler?(0.52, importStatus)
                let actual = try await Task.detached(priority: .userInitiated) {
                    try LCSDKImportPipeline.sha256Hex(ofFileAt: localFileURL)
                }.value
                guard actual.lowercased() == expected else {
                    throw LCSDKManagerError.invalidArchive(
                        "SHA-256 verification failed (expected \(expected.prefix(12))…, got \(actual.prefix(12))…)."
                    )
                }
            }

            let sdksRootURL = LCPath.studioSDKsPath
            let installed: LCInstalledSDK

            if let manifest = LCSDKImportPipeline.decodeRangeIndexIfPresent(at: localFileURL) {
                importProgress = 0.55
                importStatus = "Downloading iOS \(manifest.sdkVersion) SDK via range index…"
                progressHandler?(0.55, importStatus)

                let rangeTask = Task<LCInstalledSDK, Error>.detached(priority: .userInitiated) {
                    try await LCSDKImportPipeline.importRangeIndex(
                        manifest: manifest,
                        into: sdksRootURL,
                        onStage: { [weak self] progress, status in
                            Task { @MainActor [weak self] in
                                guard let self, self.isImporting else { return }
                                self.importProgress = progress
                                self.importStatus = status
                                progressHandler?(progress, status)
                            }
                        }
                    )
                }
                currentImportCancelHandler = { rangeTask.cancel() }
                installed = try await withTaskCancellationHandler {
                    try await rangeTask.value
                } onCancel: {
                    rangeTask.cancel()
                }
            } else {
                let tickerTask = Task { @MainActor [weak self] in
                    while !Task.isCancelled {
                        guard let self, self.isImporting else { break }
                        if progressBox.isExtracting {
                            let mapped = 0.54 + max(0, min(1, progressBox.fractionCompleted)) * 0.24
                            self.importProgress = mapped
                            progressHandler?(mapped, self.importStatus)
                        }
                        try? await Task.sleep(for: .milliseconds(120))
                    }
                }
                defer { tickerTask.cancel() }

                let archiveTask = Task.detached(priority: .userInitiated) {
                    try LCSDKImportPipeline.importArchive(
                        from: localFileURL,
                        into: sdksRootURL,
                        progressBox: progressBox,
                        sourceKind: "download",
                        onStage: { [weak self] stageProgress, status in
                            Task { @MainActor [weak self] in
                                guard let self, self.isImporting else { return }
                                let mapped = 0.52 + max(0, min(1, stageProgress)) * 0.46
                                self.importProgress = mapped
                                self.importStatus = status
                                progressHandler?(mapped, status)
                            }
                        }
                    )
                }
                currentImportCancelHandler = {
                    progressBox.cancel()
                    archiveTask.cancel()
                }
                installed = try await withTaskCancellationHandler {
                    try await archiveTask.value
                } onCancel: {
                    progressBox.cancel()
                    archiveTask.cancel()
                }
            }

            reloadSDKs()
            if !installedSDKs.contains(where: { $0.version == defaultSDKVersion }) {
                setDefaultSDK(installed.version)
            }
            importProgress = 1.0
            importStatus = "Installed \(installed.displayName)"
            progressHandler?(1.0, importStatus)
            return installed
        } catch is CancellationError {
            importStatus = ""
            importProgress = 0
            throw CancellationError()
        } catch {
            lastError = error.localizedDescription
            importStatus = ""
            importProgress = 0
            throw error
        }
    }

    func exportSDK(version: String) async throws -> URL {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let sdk = installedSDKs.first(where: { $0.version == trimmed }) else {
            throw LCSDKManagerError.notFound("iOS \(trimmed) SDK is not installed.")
        }

        let sanitizedVer = LCSDKImportPipeline.sanitizeVersionToken(sdk.version)
        let sdkRootPath = sdk.rootPath

        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager()
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: sdkRootPath, isDirectory: &isDir), isDir.boolValue else {
                throw LCSDKManagerError.notFound("SDK directory missing for iOS \(sdk.version).")
            }

            let fileName = "iPhoneOS\(sanitizedVer).sdk.zip"
            let exportURL = try lcExportArtifactFileURL(fileName: fileName, fileManager: fm)
            if fm.fileExists(atPath: exportURL.path) {
                try fm.removeItem(at: exportURL)
            }

            let mappings: [[String: Any]] = [[
                "sourcePath": sdkRootPath,
                "archivePrefix": "iPhoneOS\(sanitizedVer).sdk",
                "skipSymlinks": false,
                "excludedNames": [LCSDKImportPipeline.metadataFilename, ".DS_Store"],
            ]]
            if let archiveError = LCCreateZipArchive(exportURL.path, mappings) {
                try? fm.removeItem(at: exportURL)
                throw LCSDKManagerError.extractionFailed("Failed to export SDK archive: \(archiveError)")
            }
            guard fm.fileExists(atPath: exportURL.path) else {
                throw LCSDKManagerError.extractionFailed("Exported SDK archive was not created.")
            }
            return exportURL
        }.value
    }

    // MARK: - Legal SDK Import (Archive & Folder)

    func importSDKArchive(from zipURL: URL) async throws -> LCInstalledSDK {
        guard !isImporting else {
            throw LCSDKManagerError.extractionFailed("Another SDK import is already in progress.")
        }

        let didStartAccess = zipURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                zipURL.stopAccessingSecurityScopedResource()
            }
        }

        isImporting = true
        importStatus = "Preparing SDK archive…"
        importProgress = 0.02
        lastError = nil
        defer {
            isImporting = false
            currentImportCancelHandler = nil
        }

        let sdksRootURL = LCPath.studioSDKsPath
        let progressBox = LCSDKProgressBox()

        let tickerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isImporting else { break }
                if progressBox.isExtracting {
                    let fraction = max(0, min(1, progressBox.fractionCompleted))
                    self.importProgress = 0.05 + fraction * 0.55
                }
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
        defer {
            tickerTask.cancel()
        }

        let detachedTask = Task.detached(priority: .userInitiated) {
            try LCSDKImportPipeline.importArchive(
                from: zipURL,
                into: sdksRootURL,
                progressBox: progressBox,
                onStage: { [weak self] progress, status in
                    Task { @MainActor [weak self] in
                        guard let self, self.isImporting else { return }
                        self.importProgress = progress
                        self.importStatus = status
                    }
                }
            )
        }
        currentImportCancelHandler = {
            progressBox.cancel()
            detachedTask.cancel()
        }

        do {
            let installed = try await withTaskCancellationHandler {
                try await detachedTask.value
            } onCancel: {
                progressBox.cancel()
                detachedTask.cancel()
            }

            reloadSDKs()
            if !installedSDKs.contains(where: { $0.version == defaultSDKVersion }) {
                setDefaultSDK(installed.version)
            }
            importProgress = 1.0
            importStatus = "Installed \(installed.displayName)"
            return installed
        } catch is CancellationError {
            importStatus = ""
            importProgress = 0
            throw CancellationError()
        } catch {
            lastError = error.localizedDescription
            importStatus = ""
            importProgress = 0
            throw error
        }
    }

    func importSDKFolder(from folderURL: URL) async throws -> LCInstalledSDK {
        guard !isImporting else {
            throw LCSDKManagerError.extractionFailed("Another SDK import is already in progress.")
        }

        let didStartAccess = folderURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                folderURL.stopAccessingSecurityScopedResource()
            }
        }

        isImporting = true
        importStatus = "Inspecting SDK folder…"
        importProgress = 0.05
        lastError = nil
        defer {
            isImporting = false
            currentImportCancelHandler = nil
        }

        let sdksRootURL = LCPath.studioSDKsPath
        let detachedTask = Task.detached(priority: .userInitiated) {
            try LCSDKImportPipeline.importFolder(
                from: folderURL,
                into: sdksRootURL,
                onStage: { [weak self] progress, status in
                    Task { @MainActor [weak self] in
                        guard let self, self.isImporting else { return }
                        self.importProgress = progress
                        self.importStatus = status
                    }
                }
            )
        }
        currentImportCancelHandler = {
            detachedTask.cancel()
        }

        do {
            let installed = try await withTaskCancellationHandler {
                try await detachedTask.value
            } onCancel: {
                detachedTask.cancel()
            }

            reloadSDKs()
            if !installedSDKs.contains(where: { $0.version == defaultSDKVersion }) {
                setDefaultSDK(installed.version)
            }
            importProgress = 1.0
            importStatus = "Installed \(installed.displayName)"
            return installed
        } catch is CancellationError {
            importStatus = ""
            importProgress = 0
            throw CancellationError()
        } catch {
            lastError = error.localizedDescription
            importStatus = ""
            importProgress = 0
            throw error
        }
    }

    // MARK: - Deletion & Module Cache Management

    func deleteSDK(version: String) async throws {
        guard !LCStudioBuildManager.shared.isBuilding else {
            throw LCSDKOperationError.buildInProgress(action: "delete")
        }

        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LCSDKManagerError.notFound("Empty SDK version.")
        }

        let targetURL: URL
        if let installed = installedSDKs.first(where: { $0.version == trimmed }) {
            targetURL = installed.rootURL
        } else {
            let candidate = LCPath.studioSDKsPath.appendingPathComponent(
                "iphoneos-\(LCSDKImportPipeline.sanitizeVersionToken(trimmed))",
                isDirectory: true
            )
            guard FileManager.default.fileExists(atPath: candidate.path) else {
                throw LCSDKManagerError.notFound("iOS \(trimmed) SDK is not installed.")
            }
            targetURL = candidate
        }

        let cacheURL = moduleCacheURL(for: trimmed)

        try await Task.detached(priority: .utility) {
            let fm = FileManager()
            if fm.fileExists(atPath: targetURL.path) {
                try fm.removeItem(at: targetURL)
            }
            if fm.fileExists(atPath: cacheURL.path) {
                try? fm.removeItem(at: cacheURL)
            }
        }.value

        reloadSDKs()
        if defaultSDKVersion == trimmed {
            defaultSDKVersion = installedSDKs.first?.version ?? "27.2"
        }
    }

    func clearModuleCache(for version: String? = nil) async throws -> Int64 {
        let targetURL: URL
        let clearChildrenOnly: Bool

        if let version, !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            targetURL = moduleCacheURL(for: version)
            clearChildrenOnly = false
        } else {
            targetURL = LCPath.studioModuleCachePath
            clearChildrenOnly = true
        }

        return try await Task.detached(priority: .utility) {
            let fm = FileManager()
            guard fm.fileExists(atPath: targetURL.path) else {
                return 0
            }

            let bytesBefore = LCSDKImportPipeline.directoryByteSize(at: targetURL, fileManager: fm)

            if clearChildrenOnly {
                let items = try fm.contentsOfDirectory(at: targetURL, includingPropertiesForKeys: nil)
                for item in items {
                    try fm.removeItem(at: item)
                }
            } else {
                try fm.removeItem(at: targetURL)
            }

            return bytesBefore
        }.value
    }
}

// MARK: - Internal Operation Errors

private enum LCSDKOperationError: LocalizedError, Sendable {
    case buildInProgress(action: String)

    var errorDescription: String? {
        switch self {
        case .buildInProgress(let action):
            return "Cannot \(action) an iOS SDK while a Studio build is in progress. Stop or wait for the build to finish first."
        }
    }
}

// MARK: - Thread-Safe Progress Bridge for libarchive

private final class LCSDKProgressBox: @unchecked Sendable {
    let progress = Progress(totalUnitCount: 100)
    private let lock = NSLock()
    private var _isExtracting = false

    var isExtracting: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isExtracting
        }
        set {
            lock.lock()
            _isExtracting = newValue
            lock.unlock()
        }
    }

    var fractionCompleted: Double {
        progress.fractionCompleted
    }

    func cancel() {
        progress.cancel()
    }
}

// MARK: - Streaming Pause/Resume Download Controller

private final class LCSDKDownloadController: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let originalURL: URL
    private let destinationURL: URL
    private let onProgress: @Sendable (Double, Int64, Int64) -> Void

    private var session: URLSession?
    private var activeTask: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<URL, Error>?
    private var resumeData: Data?
    private var isPausing = false
    private var isCancelled = false
    private var isFinished = false

    init(
        url: URL,
        destinationURL: URL,
        onProgress: @escaping @Sendable (Double, Int64, Int64) -> Void
    ) {
        self.originalURL = url
        self.destinationURL = destinationURL
        self.onProgress = onProgress
        super.init()
    }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let config = URLSessionConfiguration.ephemeral
            config.waitsForConnectivity = true
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 3600
            config.httpAdditionalHeaders = [
                "User-Agent": "LiveContainerStudio/1.0 (iOS; LiveContainer)"
            ]

            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let createdSession = URLSession(configuration: config, delegate: self, delegateQueue: queue)
            let downloadTask = createdSession.downloadTask(with: originalURL)

            lock.lock()
            if isCancelled {
                lock.unlock()
                createdSession.invalidateAndCancel()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.session = createdSession
            self.activeTask = downloadTask
            self.continuation = continuation
            lock.unlock()

            downloadTask.resume()
        }
    }

    func pause() {
        lock.lock()
        guard !isFinished, !isCancelled, let task = activeTask else {
            lock.unlock()
            return
        }
        isPausing = true
        activeTask = nil
        lock.unlock()

        task.cancel { [weak self] data in
            guard let self else { return }
            self.lock.lock()
            if let data, !data.isEmpty {
                self.resumeData = data
            }
            self.lock.unlock()
        }
    }

    func resume() {
        lock.lock()
        guard !isFinished, !isCancelled, let session else {
            lock.unlock()
            return
        }
        isPausing = false
        let saved = resumeData
        resumeData = nil
        let newTask: URLSessionDownloadTask
        if let saved, !saved.isEmpty {
            newTask = session.downloadTask(withResumeData: saved)
        } else {
            newTask = session.downloadTask(with: originalURL)
        }
        activeTask = newTask
        lock.unlock()

        newTask.resume()
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        isPausing = false
        let task = activeTask
        activeTask = nil
        let sess = session
        session = nil
        resumeData = nil
        let cont = finishLocked()
        lock.unlock()

        task?.cancel()
        sess?.invalidateAndCancel()
        cont?.resume(throwing: CancellationError())
    }

    private func finishLocked() -> CheckedContinuation<URL, Error>? {
        guard !isFinished else { return nil }
        isFinished = true
        let cont = continuation
        continuation = nil
        return cont
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let fraction: Double
        if totalBytesExpectedToWrite > 0 {
            fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        } else {
            fraction = min(0.95, Double(totalBytesWritten) / Double(80 * 1024 * 1024))
        }
        onProgress(fraction, totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            lock.lock()
            let sess = self.session
            self.session = nil
            self.activeTask = nil
            let cont = finishLocked()
            lock.unlock()
            sess?.invalidateAndCancel()
            cont?.resume(throwing: LCSDKManagerError.networkError("Server returned HTTP \(http.statusCode) for \(originalURL.lastPathComponent)."))
            return
        }

        let fm = FileManager()
        do {
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: location, to: destinationURL)

            lock.lock()
            let sess = self.session
            self.session = nil
            self.activeTask = nil
            let cont = finishLocked()
            lock.unlock()
            sess?.finishTasksAndInvalidate()
            cont?.resume(returning: destinationURL)
        } catch {
            lock.lock()
            let sess = self.session
            self.session = nil
            self.activeTask = nil
            let cont = finishLocked()
            lock.unlock()
            sess?.invalidateAndCancel()
            cont?.resume(throwing: LCSDKManagerError.extractionFailed("Failed to save downloaded SDK: \(error.localizedDescription)"))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let nsErr = error as NSError

        lock.lock()
        if isPausing && !isCancelled {
            if resumeData == nil,
               let fallbackData = nsErr.userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
               !fallbackData.isEmpty {
                resumeData = fallbackData
            }
            lock.unlock()
            return
        }
        let cancelled = isCancelled || (error as? URLError)?.code == .cancelled
        let sess = self.session
        self.session = nil
        self.activeTask = nil
        let cont = finishLocked()
        lock.unlock()

        sess?.invalidateAndCancel()
        if cancelled {
            cont?.resume(throwing: CancellationError())
        } else {
            cont?.resume(throwing: LCSDKManagerError.networkError(error.localizedDescription))
        }
    }
}

// MARK: - Nonisolated SDK Import & Metadata Pipeline

private enum LCSDKImportPipeline: Sendable {
    static let metadataFilename = "lc_sdk_meta.json"

    private struct ParsedSDKSettings: Sendable {
        let version: String
        let displayName: String
        let platformName: String
        let validDeploymentTargets: [String]
        let hasSwiftTesting: Bool
    }

    static func sanitizeVersionToken(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let scalars = trimmed.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let sanitized = String(scalars)
        return sanitized.isEmpty ? "unknown" : sanitized
    }

    // MARK: - Archive Import

    static func importArchive(
        from zipURL: URL,
        into sdksRootURL: URL,
        progressBox: LCSDKProgressBox,
        sourceKind: String = "archive",
        onStage: @Sendable (Double, String) -> Void
    ) throws -> LCInstalledSDK {
        try Task.checkCancellation()

        let fm = FileManager()
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: zipURL.path, isDirectory: &isDirectory) else {
            throw LCSDKManagerError.notFound("Archive not found at \(zipURL.lastPathComponent).")
        }
        guard !isDirectory.boolValue else {
            throw LCSDKManagerError.invalidArchive("Expected a compressed archive (.zip/.tar.*), but received a directory.")
        }

        let workDir = fm.temporaryDirectory.appendingPathComponent(
            "LCSDKImport-\(UUID().uuidString)",
            isDirectory: true
        )
        let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: workDir)
        }

        onStage(0.05, "Extracting \(zipURL.lastPathComponent)…")
        progressBox.isExtracting = true
        let extractOptions: LCArchiveExtractOptions = [
            .skipUnsafeLinks,
            .stripLeadingSlashes,
            .normalizePermissions
        ]
        let extractError = LCExtractArchiveAtPath(
            zipURL.path,
            extractDir.path,
            extractOptions,
            progressBox.progress
        )
        progressBox.isExtracting = false

        if Task.isCancelled {
            throw CancellationError()
        }
        if let extractError {
            throw LCSDKManagerError.extractionFailed(extractError)
        }

        onStage(0.62, "Locating iPhoneOS SDK root…")
        guard let sdkRoot = locateSDKRoot(in: extractDir, fileManager: fm) else {
            throw LCSDKManagerError.sdkRootNotFound
        }

        return try finalizeSDKInstall(
            from: sdkRoot,
            moveSource: true,
            into: sdksRootURL,
            sourceKind: sourceKind,
            fileManager: fm,
            onStage: onStage
        )
    }

    // MARK: - Range Index Manifest Import & SHA-256 Helper

    static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 65_536) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func decodeRangeIndexIfPresent(at fileURL: URL) -> LCSDKIndexManifest? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0, size <= 32 * 1024 * 1024,
              let data = try? Data(contentsOf: fileURL),
              let firstNonWS = data.first(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }),
              firstNonWS == UInt8(ascii: "{") else {
            return nil
        }
        guard let manifest = try? JSONDecoder().decode(LCSDKIndexManifest.self, from: data),
              !manifest.sdkVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !manifest.xipURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !manifest.files.isEmpty else {
            return nil
        }
        return manifest
    }

    static func importRangeIndex(
        manifest: LCSDKIndexManifest,
        into sdksRootURL: URL,
        onStage: @Sendable (Double, String) -> Void
    ) async throws -> LCInstalledSDK {
        try Task.checkCancellation()
        let xipURL: URL
        do {
            xipURL = try LCAgentEndpointValidator.validate(manifest.xipURL)
        } catch {
            throw LCSDKManagerError.invalidIndex("Invalid xipURL in manifest: \(error.localizedDescription)")
        }

        let fm = FileManager()
        let workDir = fm.temporaryDirectory.appendingPathComponent("LCSDKRange-\(UUID().uuidString)", isDirectory: true)
        let stageRoot = workDir.appendingPathComponent("iPhoneOS\(sanitizeVersionToken(manifest.sdkVersion)).sdk", isDirectory: true)
        try fm.createDirectory(at: stageRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let totalCount = max(1, manifest.files.count)
        let canonicalRoot = stageRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

        for (idx, entry) in manifest.files.enumerated() {
            try Task.checkCancellation()
            let cleanRel = entry.path.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !cleanRel.isEmpty,
                  !cleanRel.contains(".."),
                  !cleanRel.contains("\0"),
                  entry.offset >= 0,
                  entry.length >= 0 else {
                throw LCSDKManagerError.invalidIndex("Unsafe or invalid range entry '\(entry.path)'.")
            }

            let destURL = stageRoot.appendingPathComponent(cleanRel).standardizedFileURL
            guard destURL.path.hasPrefix(rootPrefix) else {
                throw LCSDKManagerError.invalidIndex("Path traversal blocked for '\(entry.path)'.")
            }
            try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            let payload: Data
            if entry.length == 0 {
                payload = Data()
            } else {
                let endByte = entry.offset + entry.length - 1
                var req = URLRequest(url: xipURL)
                req.setValue("bytes=\(entry.offset)-\(endByte)", forHTTPHeaderField: "Range")
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse,
                      (200...299).contains(http.statusCode),
                      Int64(data.count) == entry.length else {
                    throw LCSDKManagerError.networkError("Range fetch failed for '\(cleanRel)'.")
                }
                payload = data
            }

            let expectedHash = entry.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !expectedHash.isEmpty {
                let actualHash = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
                guard actualHash == expectedHash else {
                    throw LCSDKManagerError.invalidIndex("SHA-256 mismatch for '\(cleanRel)'.")
                }
            }

            try payload.write(to: destURL, options: .atomic)

            if idx == 0 || idx % 25 == 0 || idx == totalCount - 1 {
                let frac = Double(idx + 1) / Double(totalCount)
                onStage(0.55 + frac * 0.25, "Fetching SDK files (\(idx + 1)/\(totalCount))…")
            }
        }

        let sdkRoot = locateSDKRoot(in: workDir, fileManager: fm) ?? stageRoot
        return try finalizeSDKInstall(
            from: sdkRoot,
            moveSource: true,
            into: sdksRootURL,
            sourceKind: "range-index",
            fileManager: fm,
            onStage: { stageP, msg in
                onStage(0.80 + max(0, min(1, stageP)) * 0.19, msg)
            }
        )
    }

    // MARK: - Uncompressed Folder Import

    static func importFolder(
        from folderURL: URL,
        into sdksRootURL: URL,
        onStage: @Sendable (Double, String) -> Void
    ) throws -> LCInstalledSDK {
        try Task.checkCancellation()

        let fm = FileManager()
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: folderURL.path, isDirectory: &isDirectory) else {
            throw LCSDKManagerError.notFound("Folder not found at \(folderURL.lastPathComponent).")
        }
        guard isDirectory.boolValue else {
            throw LCSDKManagerError.invalidArchive("Selected item '\(folderURL.lastPathComponent)' is not a folder.")
        }

        onStage(0.15, "Locating iPhoneOS SDK root…")
        guard let sdkRoot = locateSDKRoot(in: folderURL, fileManager: fm) else {
            throw LCSDKManagerError.sdkRootNotFound
        }

        return try finalizeSDKInstall(
            from: sdkRoot,
            moveSource: false,
            into: sdksRootURL,
            sourceKind: "folder",
            fileManager: fm,
            onStage: onStage
        )
    }

    // MARK: - Shared Validation, TBD Normalization & Atomic Installation

    private static func finalizeSDKInstall(
        from sourceSDKRoot: URL,
        moveSource: Bool,
        into sdksRootURL: URL,
        sourceKind: String,
        fileManager fm: FileManager,
        onStage: @Sendable (Double, String) -> Void
    ) throws -> LCInstalledSDK {
        try Task.checkCancellation()

        onStage(0.68, "Validating SDKSettings and libSystem.tbd…")
        let settings = try validateAndParseSDKSettings(at: sourceSDKRoot, fileManager: fm)

        try fm.createDirectory(at: sdksRootURL, withIntermediateDirectories: true)

        let stagedURL = sdksRootURL.appendingPathComponent(
            ".staging-\(UUID().uuidString)",
            isDirectory: true
        )
        defer {
            if fm.fileExists(atPath: stagedURL.path) {
                try? fm.removeItem(at: stagedURL)
            }
        }

        onStage(0.74, "Staging \(settings.displayName)…")
        if moveSource {
            do {
                try fm.moveItem(at: sourceSDKRoot, to: stagedURL)
            } catch {
                // Fall back to copy if temp directory is on a different mount point.
                try fm.copyItem(at: sourceSDKRoot, to: stagedURL)
            }
        } else {
            try fm.copyItem(at: sourceSDKRoot, to: stagedURL)
            normalizePermissions(at: stagedURL, fileManager: fm)
        }

        try Task.checkCancellation()

        onStage(0.82, "Normalizing .tbd stubs for arm64 linking…")
        _ = try LCTBDTransformer.normalizeSDKDirectory(at: stagedURL)

        try Task.checkCancellation()

        onStage(0.92, "Finalizing \(settings.displayName)…")
        let installedBytes = directoryByteSize(at: stagedURL, fileManager: fm)
        let folderName = "iphoneos-\(sanitizeVersionToken(settings.version))"
        let finalURL = sdksRootURL.appendingPathComponent(folderName, isDirectory: true)

        let installedSDK = LCInstalledSDK(
            version: settings.version,
            displayName: settings.displayName,
            rootPath: finalURL.path,
            platformName: settings.platformName,
            validDeploymentTargets: settings.validDeploymentTargets,
            hasSwiftTesting: settings.hasSwiftTesting,
            tbdNormalizedForArm64: true,
            installedBytes: installedBytes,
            installedAt: Date(),
            sourceKind: sourceKind
        )

        try writeMetadata(installedSDK, into: stagedURL)
        try atomicInstallDirectory(from: stagedURL, to: finalURL, parentDir: sdksRootURL, fileManager: fm)

        onStage(0.98, "Reloading SDK catalog…")
        return installedSDK
    }

    private static func atomicInstallDirectory(
        from stagedURL: URL,
        to finalURL: URL,
        parentDir: URL,
        fileManager fm: FileManager
    ) throws {
        if fm.fileExists(atPath: finalURL.path) {
            let backupURL = parentDir.appendingPathComponent(
                ".backup-\(UUID().uuidString)",
                isDirectory: true
            )
            try fm.moveItem(at: finalURL, to: backupURL)
            do {
                try fm.moveItem(at: stagedURL, to: finalURL)
                try? fm.removeItem(at: backupURL)
            } catch {
                try? fm.moveItem(at: backupURL, to: finalURL)
                throw error
            }
        } else {
            try fm.moveItem(at: stagedURL, to: finalURL)
        }
    }

    // MARK: - SDK Discovery & Metadata Scanning

    static func scanInstalledSDKs(at sdksRootURL: URL) -> [LCInstalledSDK] {
        let fm = FileManager()
        guard let entries = try? fm.contentsOfDirectory(
            at: sdksRootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var discovered: [LCInstalledSDK] = []

        for dirURL in entries {
            let name = dirURL.lastPathComponent
            if name.hasPrefix(".") { continue }

            let isDir = (try? dirURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }

            let metaURL = dirURL.appendingPathComponent(metadataFilename)
            if let metaData = try? Data(contentsOf: metaURL),
               let decoded = decodeMetadata(from: metaData) {
                // Rebase rootPath to the live container URL in case the iOS
                // app sandbox UUID changed across app updates or re-signing.
                let rebased = LCInstalledSDK(
                    version: decoded.version,
                    displayName: decoded.displayName,
                    rootPath: dirURL.path,
                    platformName: decoded.platformName,
                    validDeploymentTargets: decoded.validDeploymentTargets,
                    hasSwiftTesting: decoded.hasSwiftTesting,
                    tbdNormalizedForArm64: decoded.tbdNormalizedForArm64,
                    installedBytes: decoded.installedBytes,
                    installedAt: decoded.installedAt,
                    sourceKind: decoded.sourceKind
                )
                discovered.append(rebased)
            } else if let parsed = try? validateAndParseSDKSettings(at: dirURL, fileManager: fm) {
                let bytes = directoryByteSize(at: dirURL, fileManager: fm)
                let fallbackSDK = LCInstalledSDK(
                    version: parsed.version,
                    displayName: parsed.displayName,
                    rootPath: dirURL.path,
                    platformName: parsed.platformName,
                    validDeploymentTargets: parsed.validDeploymentTargets,
                    hasSwiftTesting: parsed.hasSwiftTesting,
                    tbdNormalizedForArm64: false,
                    installedBytes: bytes,
                    installedAt: (try? dirURL.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date(),
                    sourceKind: "discovered"
                )
                discovered.append(fallbackSDK)
            }
        }

        return discovered.sorted { lhs, rhs in
            compareVersions(lhs.version, rhs.version) == .orderedDescending
        }
    }

    // MARK: - SDK Root Location & Validation

    private static func locateSDKRoot(in searchRoot: URL, fileManager fm: FileManager) -> URL? {
        var queue: [(url: URL, depth: Int)] = [(searchRoot, 0)]
        var candidates: [URL] = []
        let maxDepth = 6

        var head = 0
        while head < queue.count {
            let (current, depth) = queue[head]
            head += 1

            let hasJSON = fm.fileExists(atPath: current.appendingPathComponent("SDKSettings.json").path)
            let hasPlist = fm.fileExists(atPath: current.appendingPathComponent("SDKSettings.plist").path)
            if hasJSON || hasPlist {
                candidates.append(current)
                continue
            }

            guard depth < maxDepth else { continue }

            guard let children = try? fm.contentsOfDirectory(
                at: current,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for child in children {
                let name = child.lastPathComponent
                if name == "__MACOSX" || name.hasPrefix(".") { continue }
                let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true { continue }
                if values?.isDirectory == true {
                    queue.append((child, depth + 1))
                }
            }
        }

        guard !candidates.isEmpty else { return nil }

        // Prefer iPhoneOS device SDKs containing `usr/lib/libSystem.tbd`.
        return candidates.max { lhs, rhs in
            candidateScore(lhs, fileManager: fm) < candidateScore(rhs, fileManager: fm)
        }
    }

    private static func candidateScore(_ url: URL, fileManager fm: FileManager) -> Int {
        var score = 0
        let lowerName = url.lastPathComponent.lowercased()
        if lowerName.hasSuffix(".sdk") { score += 4 }
        if lowerName.contains("iphoneos") { score += 8 }
        if lowerName.contains("simulator") || lowerName.contains("macosx") { score -= 10 }
        let libSystemPath = url.appendingPathComponent("usr/lib/libSystem.tbd").path
        if fm.fileExists(atPath: libSystemPath) { score += 16 }
        return score
    }

    private static func validateAndParseSDKSettings(
        at sdkRoot: URL,
        fileManager fm: FileManager
    ) throws -> ParsedSDKSettings {
        let jsonURL = sdkRoot.appendingPathComponent("SDKSettings.json")
        let plistURL = sdkRoot.appendingPathComponent("SDKSettings.plist")

        let settingsDict: [String: Any]
        if fm.fileExists(atPath: jsonURL.path) {
            let data = try Data(contentsOf: jsonURL)
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw LCSDKManagerError.invalidArchive("SDKSettings.json is not a valid JSON object.")
            }
            settingsDict = parsed
        } else if fm.fileExists(atPath: plistURL.path) {
            let data = try Data(contentsOf: plistURL)
            guard let parsed = try PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            ) as? [String: Any] else {
                throw LCSDKManagerError.invalidArchive("SDKSettings.plist is not a valid property list dictionary.")
            }
            settingsDict = parsed
        } else {
            throw LCSDKManagerError.sdkRootNotFound
        }

        // Verify `usr/lib/libSystem.tbd` is present (follows relative symlinks such as `libSystem.B.tbd`).
        let libSystemURL = sdkRoot.appendingPathComponent("usr/lib/libSystem.tbd")
        guard fm.fileExists(atPath: libSystemURL.path) else {
            throw LCSDKManagerError.missingLibSystem
        }

        let canonicalName = (settingsDict["CanonicalName"] as? String ?? "").lowercased()
        let defaultProps = settingsDict["DefaultProperties"] as? [String: Any]
        let supportedTargets = settingsDict["SupportedTargets"] as? [String: Any]
        let iphoneTarget = supportedTargets?["iphoneos"] as? [String: Any]

        let rawPlatform = (defaultProps?["PLATFORM_NAME"] as? String)
            ?? (iphoneTarget?["CanonicalName"] as? String)
            ?? (canonicalName.isEmpty ? "iphoneos" : canonicalName.trimmingCharacters(in: CharacterSet(charactersIn: "0123456789.")))
        let platformName = rawPlatform.lowercased().isEmpty ? "iphoneos" : rawPlatform.lowercased()

        let disallowedPlatforms = [
            "macosx", "iphonesimulator", "watchos", "watchsimulator",
            "appletvos", "appletvsimulator", "xros", "xrsimulator", "driverkit"
        ]
        if disallowedPlatforms.contains(where: { platformName.hasPrefix($0) || canonicalName.hasPrefix($0) }) {
            throw LCSDKManagerError.invalidArchive(
                "Found '\(canonicalName.isEmpty ? platformName : canonicalName)' SDK; LiveContainer Studio requires an iPhoneOS (iphoneos) SDK."
            )
        }

        let version = extractVersion(
            from: settingsDict,
            canonicalName: canonicalName,
            folderName: sdkRoot.lastPathComponent
        )
        guard !version.isEmpty else {
            throw LCSDKManagerError.invalidArchive("SDKSettings is missing a valid Version number.")
        }

        let rawDisplayName = (settingsDict["DisplayName"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let displayName: String
        if rawDisplayName.isEmpty {
            displayName = "iOS \(version) SDK"
        } else if rawDisplayName.localizedCaseInsensitiveContains("sdk") {
            displayName = rawDisplayName
        } else {
            displayName = "\(rawDisplayName) SDK"
        }

        let parsedTargets = extractValidDeploymentTargets(
            from: settingsDict,
            iphoneTarget: iphoneTarget,
            supportedTargets: supportedTargets,
            version: version
        )

        let hasSwiftTesting = detectSwiftTesting(at: sdkRoot, fileManager: fm)

        return ParsedSDKSettings(
            version: version,
            displayName: displayName,
            platformName: "iphoneos",
            validDeploymentTargets: parsedTargets,
            hasSwiftTesting: hasSwiftTesting
        )
    }

    private static func extractVersion(
        from settings: [String: Any],
        canonicalName: String,
        folderName: String
    ) -> String {
        if let direct = settings["Version"] as? String {
            let trimmed = direct.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        if let minimal = settings["MinimalDisplayName"] as? String {
            let trimmed = minimal.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        if let fromCanonical = firstVersionPattern(in: canonicalName) {
            return fromCanonical
        }
        if let fromFolder = firstVersionPattern(in: folderName) {
            return fromFolder
        }
        return ""
    }

    private static func firstVersionPattern(in string: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"\d+(?:\.\d+)+"#) else {
            return nil
        }
        let range = NSRange(string.startIndex..<string.endIndex, in: string)
        guard let match = regex.firstMatch(in: string, range: range),
              let swiftRange = Range(match.range, in: string) else {
            return nil
        }
        return String(string[swiftRange])
    }

    private static func extractValidDeploymentTargets(
        from settings: [String: Any],
        iphoneTarget: [String: Any]?,
        supportedTargets: [String: Any]?,
        version: String
    ) -> [String] {
        var targets: [String]? = iphoneTarget?["ValidDeploymentTargets"] as? [String]

        if targets == nil || targets?.isEmpty == true, let supportedTargets {
            for value in supportedTargets.values {
                if let dict = value as? [String: Any],
                   let candidate = dict["ValidDeploymentTargets"] as? [String],
                   !candidate.isEmpty {
                    targets = candidate
                    break
                }
            }
        }

        if targets == nil || targets?.isEmpty == true {
            targets = settings["ValidDeploymentTargets"] as? [String]
        }

        if targets == nil || targets?.isEmpty == true,
           let catalog = LCSDKCatalogEntry.builtInCatalog.first(where: { $0.version == version }) {
            targets = catalog.validDeploymentTargets
        }

        let resolved = (targets ?? ["16.0", "17.0", "18.0", "26.0", "27.0"])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var unique: [String] = []
        var seen = Set<String>()
        for item in resolved where seen.insert(item).inserted {
            if compareVersions(item, version) != .orderedDescending {
                unique.append(item)
            }
        }
        if unique.isEmpty {
            unique = [version]
        }
        return unique.sorted { compareVersions($0, $1) == .orderedAscending }
    }

    private static func detectSwiftTesting(at sdkRoot: URL, fileManager fm: FileManager) -> Bool {
        let probePaths = [
            "Developer/Library/Frameworks/Testing.framework",
            "System/Library/Frameworks/Testing.framework",
            "usr/lib/swift/Testing.swiftmodule",
            "usr/lib/swift/Testing.framework"
        ]
        return probePaths.contains { rel in
            fm.fileExists(atPath: sdkRoot.appendingPathComponent(rel).path)
        }
    }

    // MARK: - Filesystem & Metadata Helpers

    private static func normalizePermissions(at rootURL: URL, fileManager fm: FileManager) {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]
        if let rootAttrs = try? fm.attributesOfItem(atPath: rootURL.path),
           let mode = (rootAttrs[.posixPermissions] as? NSNumber)?.intValue {
            try? fm.setAttributes([.posixPermissions: (mode | 0o700) & 0o777], ofItemAtPath: rootURL.path)
        }

        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: nil
        ) else {
            return
        }

        for case let itemURL as URL in enumerator {
            let values = try? itemURL.resourceValues(forKeys: keys)
            if values?.isSymbolicLink == true { continue }
            guard let attrs = try? fm.attributesOfItem(atPath: itemURL.path),
                  let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue else {
                continue
            }
            if values?.isDirectory == true {
                let updated = (mode | 0o700) & 0o777
                if updated != mode {
                    try? fm.setAttributes([.posixPermissions: updated], ofItemAtPath: itemURL.path)
                }
            } else if values?.isRegularFile == true {
                let updated = (mode | 0o600) & 0o777
                if updated != mode {
                    try? fm.setAttributes([.posixPermissions: updated], ofItemAtPath: itemURL.path)
                }
            }
        }
    }

    static func directoryByteSize(at url: URL, fileManager fm: FileManager) -> Int64 {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: nil
        ) else {
            return 0
        }

        var total: Int64 = 0
        for case let itemURL as URL in enumerator {
            guard let values = try? itemURL.resourceValues(forKeys: keys),
                  values.isSymbolicLink != true,
                  values.isRegularFile == true,
                  let size = values.fileSize else {
                continue
            }
            total += Int64(size)
        }
        return total
    }

    private static func writeMetadata(_ sdk: LCInstalledSDK, into directoryURL: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(sdk)
        let metaURL = directoryURL.appendingPathComponent(metadataFilename)
        try data.write(to: metaURL, options: .atomic)
    }

    private static func decodeMetadata(from data: Data) -> LCInstalledSDK? {
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        if let decoded = try? isoDecoder.decode(LCInstalledSDK.self, from: data) {
            return decoded
        }
        let defaultDecoder = JSONDecoder()
        return try? defaultDecoder.decode(LCInstalledSDK.self, from: data)
    }

    static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lhsParts = lhs.split(separator: ".")
        let rhsParts = rhs.split(separator: ".")
        let maxCount = max(lhsParts.count, rhsParts.count)

        for i in 0..<maxCount {
            let lToken = i < lhsParts.count ? String(lhsParts[i]) : "0"
            let rToken = i < rhsParts.count ? String(rhsParts[i]) : "0"

            if let lInt = Int(lToken), let rInt = Int(rToken) {
                if lInt != rInt {
                    return lInt < rInt ? .orderedAscending : .orderedDescending
                }
            } else {
                let cmp = lToken.compare(rToken, options: .numeric)
                if cmp != .orderedSame {
                    return cmp
                }
            }
        }
        return .orderedSame
    }

    // MARK: - Online GitHub SDK Discovery

    private struct GitHubRelease: Decodable, Sendable {
        struct Asset: Decodable, Sendable {
            let name: String
            let browserDownloadURL: String
            let size: Int64?

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
                case size
            }
        }

        let tagName: String
        let name: String?
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case assets
        }
    }

    private struct GitHubContentItem: Decodable, Sendable {
        let name: String
        let type: String
        let size: Int64?
        let downloadURL: String?

        enum CodingKeys: String, CodingKey {
            case name
            case type
            case size
            case downloadURL = "download_url"
        }
    }

    static func normalizeGitHubRepo(_ raw: String) throws -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://github.com/", "http://github.com/", "github.com/"] {
            if cleaned.lowercased().hasPrefix(prefix) {
                cleaned = String(cleaned.dropFirst(prefix.count))
                break
            }
        }
        if cleaned.hasSuffix(".git") {
            cleaned = String(cleaned.dropLast(4))
        }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        let parts = cleaned.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let validChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        guard parts.count == 2,
              !parts[0].isEmpty, !parts[1].isEmpty,
              parts[0].unicodeScalars.allSatisfy({ validChars.contains($0) }),
              parts[1].unicodeScalars.allSatisfy({ validChars.contains($0) }) else {
            throw LCSDKManagerError.networkError("Invalid GitHub repository '\(raw)'. Expected 'owner/repo' (e.g. 'theos/sdks').")
        }
        return "\(parts[0])/\(parts[1])"
    }

    static func searchOnlineSDKs(
        query: String?,
        repos: [String]
    ) async throws -> [LCSDKRemoteCandidate] {
        var collected: [LCSDKRemoteCandidate] = []
        var repoErrors: [String] = []
        var succeededRepoCount = 0

        for repo in repos {
            try Task.checkCancellation()
            do {
                let repoCandidates = try await fetchCandidatesFromGitHubRepo(repo)
                succeededRepoCount += 1
                collected.append(contentsOf: repoCandidates)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                repoErrors.append("\(repo): \(error.localizedDescription)")
            }
        }

        if succeededRepoCount == 0 && collected.isEmpty && !repoErrors.isEmpty {
            throw LCSDKManagerError.networkError(
                "Failed to query GitHub SDK repositories (\(repoErrors.joined(separator: "; ")))."
            )
        }

        // Deduplicate by downloadURL while preserving discovery order.
        var seenURLs = Set<String>()
        var unique: [LCSDKRemoteCandidate] = []
        unique.reserveCapacity(collected.count)
        for candidate in collected {
            let key = candidate.downloadURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty && seenURLs.insert(key).inserted {
                unique.append(candidate)
            }
        }

        // Optional version/substring filter.
        let filtered: [LCSDKRemoteCandidate]
        if let rawQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines), !rawQuery.isEmpty {
            let lowered = rawQuery.lowercased()
            let strippedVersionQuery: String = {
                if lowered.hasPrefix("ios ") {
                    return String(lowered.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                }
                if lowered.hasPrefix("iphoneos") {
                    return String(lowered.dropFirst(8)).trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
                }
                return lowered
            }()

            filtered = unique.filter { item in
                let verLower = item.version.lowercased()
                if verLower.contains(lowered) || (!strippedVersionQuery.isEmpty && verLower.contains(strippedVersionQuery)) {
                    return true
                }
                if item.filename.lowercased().contains(lowered)
                    || item.sourceRepo.lowercased().contains(lowered)
                    || item.releaseTag.lowercased().contains(lowered)
                    || item.notes.lowercased().contains(lowered) {
                    return true
                }
                return false
            }
        } else {
            filtered = unique
        }

        return filtered.sorted { lhs, rhs in
            let verOrder = compareVersions(lhs.version, rhs.version)
            if verOrder != .orderedSame {
                return verOrder == .orderedDescending
            }
            if lhs.filename != rhs.filename {
                return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending
            }
            return lhs.sourceRepo < rhs.sourceRepo
        }
    }

    private static func fetchCandidatesFromGitHubRepo(_ repo: String) async throws -> [LCSDKRemoteCandidate] {
        var releaseError: Error?
        var releaseCandidates: [LCSDKRemoteCandidate] = []

        if let releasesURL = URL(string: "https://api.github.com/repos/\(repo)/releases?per_page=30") {
            do {
                let data = try await fetchGitHubAPI(url: releasesURL)
                let releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
                for release in releases {
                    let releaseLabel = release.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let noteText = releaseLabel.isEmpty
                        ? "GitHub release \(release.tagName) from \(repo)"
                        : "\(releaseLabel) (\(release.tagName)) from \(repo)"

                    for asset in release.assets {
                        guard let parsed = parseRemoteSDKFilename(asset.name),
                              !asset.browserDownloadURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            continue
                        }
                        releaseCandidates.append(
                            LCSDKRemoteCandidate(
                                version: parsed.version,
                                filename: asset.name,
                                downloadURL: asset.browserDownloadURL,
                                sourceRepo: repo,
                                releaseTag: release.tagName,
                                sizeBytes: asset.size,
                                archiveFormat: parsed.archiveFormat,
                                notes: noteText
                            )
                        )
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                releaseError = error
            }
        }

        if !releaseCandidates.isEmpty {
            return releaseCandidates
        }

        // Fallback to `/contents` for repos like `theos/sdks` that host archives directly in the repository tree.
        guard let contentsURL = URL(string: "https://api.github.com/repos/\(repo)/contents") else {
            if let releaseError { throw releaseError }
            return []
        }

        do {
            let data = try await fetchGitHubAPI(url: contentsURL)
            let items = try JSONDecoder().decode([GitHubContentItem].self, from: data)
            var treeCandidates: [LCSDKRemoteCandidate] = []

            for item in items where item.type.lowercased() == "file" {
                guard let downloadURL = item.downloadURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !downloadURL.isEmpty,
                      let parsed = parseRemoteSDKFilename(item.name) else {
                    continue
                }
                // Skip tiny Git LFS pointer stubs (< 512 bytes).
                if let size = item.size, size < 512 {
                    continue
                }
                treeCandidates.append(
                    LCSDKRemoteCandidate(
                        version: parsed.version,
                        filename: item.name,
                        downloadURL: downloadURL,
                        sourceRepo: repo,
                        releaseTag: "tree",
                        sizeBytes: item.size,
                        archiveFormat: parsed.archiveFormat,
                        notes: "Repository tree archive from \(repo)"
                    )
                )
            }
            return treeCandidates
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let releaseError {
                throw releaseError
            }
            throw error
        }
    }

    private static func fetchGitHubAPI(url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("LiveContainer-Builder", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LCSDKManagerError.networkError("Invalid HTTP response from GitHub API.")
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 403 || http.statusCode == 429 {
                throw LCSDKManagerError.networkError("GitHub API rate limit reached (HTTP \(http.statusCode)). Try again shortly or provide a direct SDK URL.")
            }
            throw LCSDKManagerError.networkError("GitHub API returned HTTP \(http.statusCode) for \(url.path).")
        }
        return data
    }

    private static func parseRemoteSDKFilename(_ filename: String) -> (version: String, archiveFormat: String)? {
        let lower = filename.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lower.contains("iphoneos"),
              !lower.contains("simulator"),
              lower.contains("sdk") else {
            return nil
        }

        let formatMap: [(suffix: String, format: String)] = [
            (".tar.xz", "tar.xz"),
            (".txz", "tar.xz"),
            (".tar.gz", "tar.gz"),
            (".tgz", "tar.gz"),
            (".tar.bz2", "tar.bz2"),
            (".tar.zst", "tar.zst"),
            (".zip", "zip")
        ]

        guard let matchedFormat = formatMap.first(where: { lower.hasSuffix($0.suffix) })?.format else {
            return nil
        }

        guard let regex = try? NSRegularExpression(pattern: #"(?i)iphoneos[._-]?(\d+(?:\.\d+)*)"#) else {
            return nil
        }
        let range = NSRange(filename.startIndex..<filename.endIndex, in: filename)
        guard let match = regex.firstMatch(in: filename, range: range),
              match.numberOfRanges >= 2,
              let verRange = Range(match.range(at: 1), in: filename) else {
            return nil
        }

        let version = String(filename[verRange])
        guard !version.isEmpty else { return nil }
        return (version, matchedFormat)
    }

    // MARK: - SDK Verification & Repair

    static func verifySDK(version: String, rootURL: URL) -> LCSDKVerificationReport {
        let fm = FileManager()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            let issue = "SDK directory not found at \(rootURL.path)."
            return LCSDKVerificationReport(
                version: version,
                rootPath: rootURL.path,
                isValid: false,
                hasSDKSettings: false,
                hasLibSystemTBD: false,
                hasSwiftStdlib: false,
                hasUIKitFramework: false,
                hasSwiftUIFramework: false,
                tbdNormalizedForArm64: false,
                tbdFilesChecked: 0,
                tbdFilesNeedingArm64: 0,
                diskBytes: 0,
                issues: [issue],
                summary: "iOS \(version) SDK is missing."
            )
        }

        var issues: [String] = []

        // 1. SDKSettings.json or SDKSettings.plist
        let jsonURL = rootURL.appendingPathComponent("SDKSettings.json")
        let plistURL = rootURL.appendingPathComponent("SDKSettings.plist")
        let hasSDKSettings: Bool = {
            if fm.fileExists(atPath: jsonURL.path),
               let data = try? Data(contentsOf: jsonURL),
               (try? JSONSerialization.jsonObject(with: data)) is [String: Any] {
                return true
            }
            if fm.fileExists(atPath: plistURL.path),
               let data = try? Data(contentsOf: plistURL),
               (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) is [String: Any] {
                return true
            }
            return false
        }()
        if !hasSDKSettings {
            issues.append("Missing or unreadable SDKSettings.json / SDKSettings.plist.")
        }

        // 2. usr/lib/libSystem.tbd
        let hasLibSystemTBD = fm.fileExists(atPath: rootURL.appendingPathComponent("usr/lib/libSystem.tbd").path)
        if !hasLibSystemTBD {
            issues.append("Missing usr/lib/libSystem.tbd.")
        }

        // 3. Swift stdlib (Swift.swiftmodule or Swift.tbd / libswiftCore.tbd)
        let swiftStdlibProbes = [
            "usr/lib/swift/Swift.swiftmodule",
            "usr/lib/swift/Swift.tbd",
            "usr/lib/swift/libswiftCore.tbd"
        ]
        let hasSwiftStdlib = swiftStdlibProbes.contains { rel in
            fm.fileExists(atPath: rootURL.appendingPathComponent(rel).path)
        }
        if !hasSwiftStdlib {
            issues.append("Missing Swift stdlib (usr/lib/swift/Swift.swiftmodule or Swift.tbd).")
        }

        // 4. UIKit.framework
        let hasUIKitFramework = fm.fileExists(
            atPath: rootURL.appendingPathComponent("System/Library/Frameworks/UIKit.framework").path
        )
        if !hasUIKitFramework {
            issues.append("Missing System/Library/Frameworks/UIKit.framework.")
        }

        // 5. SwiftUI.framework
        let hasSwiftUIFramework = fm.fileExists(
            atPath: rootURL.appendingPathComponent("System/Library/Frameworks/SwiftUI.framework").path
        )
        if !hasSwiftUIFramework {
            issues.append("Missing System/Library/Frameworks/SwiftUI.framework.")
        }

        // 6. Scan .tbd files for arm64e.x1-ios or missing arm64-ios
        var tbdFilesChecked = 0
        var tbdFilesNeedingArm64 = 0
        let resourceKeys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey]
        if let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [],
            errorHandler: nil
        ) {
            for case let fileURL as URL in enumerator {
                guard fileURL.pathExtension.lowercased() == "tbd" else { continue }
                let values = try? fileURL.resourceValues(forKeys: resourceKeys)
                if values?.isSymbolicLink == true { continue }
                guard values?.isRegularFile == true else { continue }
                guard let data = try? Data(contentsOf: fileURL),
                      let text = String(data: data, encoding: .utf8) else {
                    continue
                }
                tbdFilesChecked += 1
                if text.range(of: "arm64e", options: .caseInsensitive) != nil,
                   LCTBDTransformer.transformTBDText(text).changed {
                    tbdFilesNeedingArm64 += 1
                }
            }
        }

        let tbdNormalizedForArm64 = tbdFilesChecked > 0 && tbdFilesNeedingArm64 == 0
        if tbdFilesChecked == 0 {
            issues.append("No .tbd stub files found in SDK.")
        } else if tbdFilesNeedingArm64 > 0 {
            issues.append("\(tbdFilesNeedingArm64) of \(tbdFilesChecked) .tbd file(s) still need arm64-ios normalization (run repair).")
        }

        let diskBytes = directoryByteSize(at: rootURL, fileManager: fm)
        let isValid = hasSDKSettings
            && hasLibSystemTBD
            && hasSwiftStdlib
            && hasUIKitFramework
            && hasSwiftUIFramework
            && tbdNormalizedForArm64

        let sizeStr = ByteCountFormatter.string(fromByteCount: max(0, diskBytes), countStyle: .file)
        let summary: String
        if isValid {
            summary = "iOS \(version) SDK verified OK (\(tbdFilesChecked) .tbd stubs normalized for arm64-ios, \(sizeStr))."
        } else {
            summary = "iOS \(version) SDK has \(issues.count) issue(s): \(issues.joined(separator: " "))"
        }

        return LCSDKVerificationReport(
            version: version,
            rootPath: rootURL.path,
            isValid: isValid,
            hasSDKSettings: hasSDKSettings,
            hasLibSystemTBD: hasLibSystemTBD,
            hasSwiftStdlib: hasSwiftStdlib,
            hasUIKitFramework: hasUIKitFramework,
            hasSwiftUIFramework: hasSwiftUIFramework,
            tbdNormalizedForArm64: tbdNormalizedForArm64,
            tbdFilesChecked: tbdFilesChecked,
            tbdFilesNeedingArm64: tbdFilesNeedingArm64,
            diskBytes: diskBytes,
            issues: issues,
            summary: summary
        )
    }

    static func repairSDK(
        at rootURL: URL,
        existingSDK: LCInstalledSDK?,
        fallbackVersion: String
    ) throws -> String {
        try Task.checkCancellation()
        let fm = FileManager()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw LCSDKManagerError.notFound("SDK directory missing at \(rootURL.path).")
        }

        _ = try LCTBDTransformer.normalizeSDKDirectory(at: rootURL)
        try Task.checkCancellation()

        let installedBytes = directoryByteSize(at: rootURL, fileManager: fm)
        let refreshedSDK: LCInstalledSDK

        if let existingSDK {
            refreshedSDK = LCInstalledSDK(
                version: existingSDK.version,
                displayName: existingSDK.displayName,
                rootPath: rootURL.path,
                platformName: existingSDK.platformName,
                validDeploymentTargets: existingSDK.validDeploymentTargets,
                hasSwiftTesting: detectSwiftTesting(at: rootURL, fileManager: fm),
                tbdNormalizedForArm64: true,
                installedBytes: installedBytes,
                installedAt: existingSDK.installedAt,
                sourceKind: existingSDK.sourceKind
            )
        } else if let parsed = try? validateAndParseSDKSettings(at: rootURL, fileManager: fm) {
            refreshedSDK = LCInstalledSDK(
                version: parsed.version,
                displayName: parsed.displayName,
                rootPath: rootURL.path,
                platformName: parsed.platformName,
                validDeploymentTargets: parsed.validDeploymentTargets,
                hasSwiftTesting: parsed.hasSwiftTesting,
                tbdNormalizedForArm64: true,
                installedBytes: installedBytes,
                installedAt: Date(),
                sourceKind: "repaired"
            )
        } else {
            refreshedSDK = LCInstalledSDK(
                version: fallbackVersion,
                displayName: "iOS \(fallbackVersion) SDK",
                rootPath: rootURL.path,
                platformName: "iphoneos",
                validDeploymentTargets: [fallbackVersion],
                hasSwiftTesting: detectSwiftTesting(at: rootURL, fileManager: fm),
                tbdNormalizedForArm64: true,
                installedBytes: installedBytes,
                installedAt: Date(),
                sourceKind: "repaired"
            )
        }

        try writeMetadata(refreshedSDK, into: rootURL)
        return refreshedSDK.version
    }
}
