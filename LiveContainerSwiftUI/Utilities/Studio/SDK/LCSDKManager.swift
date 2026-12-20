//
//  LCSDKManager.swift
//  LiveContainerSwiftUI
//
//  Multi-SDK manager and legal Xcode SDK importer for LiveContainer Studio.
//  Handles catalog CRUD, deployment target resolution, resumable HTTPS SDK
//  downloads, archive/folder imports, export, deletion, and module caches.
//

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
    @ObservationIgnored private var activeDownloadController: LCResumableDownloadController?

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
        let progressBox = LCResumableProgressBox()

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

            let controller = LCResumableDownloadController(
                url: validatedURL,
                destinationURL: downloadedFileURL,
                fallbackExpectedBytes: 80 * 1024 * 1024,
                artifactLabel: "SDK",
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

            let localFileURL: URL
            do {
                localFileURL = try await withTaskCancellationHandler {
                    try await controller.start()
                } onCancel: {
                    controller.cancel()
                }
            } catch let downloadError as LCResumableDownloadError {
                switch downloadError {
                case .saveFailed:
                    throw LCSDKManagerError.extractionFailed(downloadError.localizedDescription)
                case .httpError, .networkError:
                    throw LCSDKManagerError.networkError(downloadError.localizedDescription)
                }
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
                    try LCSharedFormatters.sha256Hex(ofFileAt: localFileURL)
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
        let progressBox = LCResumableProgressBox()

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
