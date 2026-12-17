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

    @ObservationIgnored private static let defaultSDKVersionKey = "LCStudio.DefaultSDKVersion"
    @ObservationIgnored private static let fallbackDeploymentTargets = ["16.0", "17.0", "18.0", "26.0", "27.0"]
    @ObservationIgnored private var currentImportCancelHandler: (@Sendable () -> Void)?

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

    func cancelImport() {
        currentImportCancelHandler?()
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
            throw LCSDKOperationError.buildInProgress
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
    case buildInProgress

    var errorDescription: String? {
        switch self {
        case .buildInProgress:
            return "Cannot delete an iOS SDK while a Studio build is in progress. Stop or wait for the build to finish first."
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
            sourceKind: "archive",
            fileManager: fm,
            onStage: onStage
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
}
