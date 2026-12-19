//
//  LCToolchainManager.swift
//  LiveContainerSwiftUI
//
//  Manages the on-device Swift + Clang + ld64.lld compiler framework
//  (`LCToolchain.framework`): discovery across Embedded / Application Support /
//  Documents / Custom paths, AMFI-safe Mach-O & code-signature verification
//  (never `dlopen`ing unsigned binaries), GitHub Releases discovery, streaming
//  pause/resume HTTPS download with SHA-256 verification, local archive import,
//  LZFSE compiler-rt unpacking, and P12 Mach-O re-signing via `LCUtils`.
//

import Compression
import CryptoKit
import Darwin
import Foundation
import MachO
import Observation

// MARK: - Public Contract Models

enum LCToolchainInstallLocation: String, Codable, Sendable {
    case embedded, downloaded, custom, notInstalled
}

enum LCToolchainSignatureState: String, Codable, Sendable {
    case embeddedTrusted, signedValid, unsignedOrInvalid, unknown
}

struct LCToolchainReleaseAsset: Identifiable, Codable, Sendable {
    let id: String
    let tagName: String
    let releaseName: String
    let assetName: String
    let downloadURL: String
    let sha256URL: String?
    let sizeBytes: Int64
    let publishedAt: String?
}

struct LCToolchainInspection: Sendable {
    let location: LCToolchainInstallLocation
    let frameworkPath: String?
    let binaryPath: String?
    let signatureState: LCToolchainSignatureState
    let swiftTag: String?
    let builtWithSDKVersion: String?
    let hasSwiftFrontend: Bool
    let hasClang: Bool
    let hasLinker: Bool
    let macroPluginCount: Int
    let hasInProcessPluginServer: Bool
    let hasMacroOSCompat: Bool
    let hasResourceDir: Bool
    let hasCompilerRT: Bool
    let diskBytes: Int64
    let issues: [String]
    let summary: String

    var isReadyForOnDeviceBuild: Bool {
        binaryPath != nil &&
        hasSwiftFrontend &&
        hasLinker &&
        (signatureState == .embeddedTrusted || signatureState == .signedValid)
    }
}

// MARK: - Errors

enum LCToolchainManagerError: LocalizedError, Sendable {
    case busy(String)
    case invalidRepository(String)
    case invalidURL(String)
    case networkError(String)
    case sha256Mismatch(expected: String, actual: String)
    case extractionFailed(String)
    case invalidFramework(String)
    case decompressionFailed(String)
    case signingUnavailable(String)
    case signingFailed(String)
    case notInstalled(String)

    var errorDescription: String? {
        switch self {
        case .busy(let detail):
            return detail
        case .invalidRepository(let detail):
            return "Invalid GitHub repository: \(detail)"
        case .invalidURL(let detail):
            return detail
        case .networkError(let detail):
            return "Network error: \(detail)"
        case .sha256Mismatch(let expected, let actual):
            return "SHA-256 verification failed (expected \(expected.prefix(12))…, got \(actual.prefix(12))…)."
        case .extractionFailed(let detail):
            return "Toolchain extraction failed: \(detail)"
        case .invalidFramework(let detail):
            return "Invalid LCToolchain package: \(detail)"
        case .decompressionFailed(let detail):
            return "Compiler runtime decompression failed: \(detail)"
        case .signingUnavailable(let detail):
            return detail
        case .signingFailed(let detail):
            return "Code signing failed: \(detail)"
        case .notInstalled(let detail):
            return detail
        }
    }
}

// MARK: - On-Device Toolchain Manager

@MainActor
@Observable
final class LCToolchainManager {
    static let shared = LCToolchainManager()
    nonisolated static let defaultReleaseRepo = "user01816362/LiveContainer"

    nonisolated static var managedToolchainDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("Toolchain", isDirectory: true)
    }

    nonisolated static var managedFrameworkURL: URL {
        managedToolchainDirectory.appendingPathComponent("LCToolchain.framework", isDirectory: true)
    }

    nonisolated static var compilerRTCacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("StudioToolchainRT", isDirectory: true)
    }

    // MARK: - Observed State

    private(set) var inspection: LCToolchainInspection
    private(set) var isDownloading: Bool = false
    private(set) var isDownloadPaused: Bool = false
    private(set) var downloadProgress: Double = 0
    private(set) var statusMessage: String = ""
    var lastError: String? = nil
    private(set) var availableReleases: [LCToolchainReleaseAsset] = []
    private(set) var isFetchingReleases: Bool = false

    @ObservationIgnored private var activeDownloadController: LCToolchainDownloadController?
    @ObservationIgnored private var activeCancelHandler: (@Sendable () -> Void)?

    private init() {
        self.inspection = Self.inspectToolchain(customPath: nil)
    }

    // MARK: - Inspection & Verification

    @discardableResult
    func refreshInspection(customPath: String? = nil) -> LCToolchainInspection {
        let result = Self.inspectToolchain(customPath: customPath)
        self.inspection = result
        return result
    }

    func verifyToolchain(customPath: String? = nil) -> LCToolchainInspection {
        lastError = nil
        let result = refreshInspection(customPath: customPath)
        LCStudioBuildManager.shared.refreshToolchainAvailability()
        return result
    }

    nonisolated func hasP12SigningCertificate() -> Bool {
        guard let data = LCUtils.certificateData(), !data.isEmpty else {
            return false
        }
        return true
    }

    // MARK: - GitHub Releases Discovery

    func fetchAvailableReleases(repo: String = LCToolchainManager.defaultReleaseRepo) async throws -> [LCToolchainReleaseAsset] {
        let cleanedRepo = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = cleanedRepo.split(separator: "/").map(String.init)
        guard parts.count == 2,
              !parts[0].isEmpty, !parts[1].isEmpty,
              !parts[0].contains(".."), !parts[1].contains(".."),
              cleanedRepo.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw LCToolchainManagerError.invalidRepository("Expected 'owner/repo', got '\(repo)'.")
        }

        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "api.github.com"
        comps.path = "/repos/\(parts[0])/\(parts[1])/releases"
        comps.queryItems = [URLQueryItem(name: "per_page", value: "20")]
        guard let endpointURL = comps.url else {
            throw LCToolchainManagerError.invalidRepository("Could not build GitHub Releases URL for '\(cleanedRepo)'.")
        }

        isFetchingReleases = true
        lastError = nil
        defer { isFetchingReleases = false }

        do {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 60
            config.httpAdditionalHeaders = [
                "Accept": "application/vnd.github+json",
                "User-Agent": "LiveContainerStudio/1.0 (iOS; LiveContainer)",
                "X-GitHub-Api-Version": "2022-11-28"
            ]
            let session = URLSession(configuration: config)
            defer { session.finishTasksAndInvalidate() }

            let (data, response) = try await session.data(from: endpointURL)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw LCToolchainManagerError.networkError("GitHub Releases API returned HTTP \(http.statusCode).")
            }

            let decoded = try JSONDecoder().decode([GitHubReleasePayload].self, from: data)
            var matchedAssets: [LCToolchainReleaseAsset] = []

            for release in decoded where !release.draft {
                let shaAssetsByLowerName: [String: String] = Dictionary(
                    uniqueKeysWithValues: release.assets.compactMap { asset in
                        let lower = asset.name.lowercased()
                        guard lower.hasSuffix(".sha256") else { return nil }
                        return (lower, asset.browserDownloadURL)
                    }
                )

                for asset in release.assets {
                    let lower = asset.name.lowercased()
                    guard lower.contains("lctoolchain"),
                          !lower.hasSuffix(".sha256"),
                          (lower.hasSuffix(".zip") || lower.hasSuffix(".tar.xz") || lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tgz")) else {
                        continue
                    }

                    let directShaKey = "\(lower).sha256"
                    let stemShaKey = "\(Self.stripArchiveExtension(lower)).sha256"
                    let sha256URL = shaAssetsByLowerName[directShaKey] ?? shaAssetsByLowerName[stemShaKey]

                    let displayReleaseName = release.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let resolvedReleaseName = (displayReleaseName?.isEmpty == false) ? displayReleaseName! : release.tagName

                    matchedAssets.append(LCToolchainReleaseAsset(
                        id: "\(release.tagName)/\(asset.id)/\(asset.name)",
                        tagName: release.tagName,
                        releaseName: resolvedReleaseName,
                        assetName: asset.name,
                        downloadURL: asset.browserDownloadURL,
                        sha256URL: sha256URL,
                        sizeBytes: asset.size,
                        publishedAt: release.publishedAt
                    ))
                }
            }

            self.availableReleases = matchedAssets
            return matchedAssets
        } catch {
            self.lastError = error.localizedDescription
            throw error
        }
    }

    // MARK: - Download, Import, Sign, Delete

    func downloadAndInstallToolchain(
        from urlString: String,
        expectedSHA256: String? = nil
    ) async throws -> LCToolchainInspection {
        guard !isDownloading else {
            throw LCToolchainManagerError.busy("A toolchain download or import is already in progress.")
        }

        let validatedURL: URL
        do {
            validatedURL = try LCAgentEndpointValidator.validate(urlString)
        } catch {
            throw LCToolchainManagerError.invalidURL(error.localizedDescription)
        }

        let matchedSidecarSHA256URL: String? = availableReleases.first(where: {
            $0.downloadURL == validatedURL.absoluteString
        })?.sha256URL

        isDownloading = true
        isDownloadPaused = false
        downloadProgress = 0.01
        statusMessage = "Connecting to \(validatedURL.host ?? validatedURL.lastPathComponent)…"
        lastError = nil

        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LCToolchainDownload-\(UUID().uuidString)",
            isDirectory: true
        )
        let filename = validatedURL.lastPathComponent.isEmpty ? "LCToolchain.zip" : validatedURL.lastPathComponent
        let downloadedArchiveURL = workDir.appendingPathComponent(filename)
        let progressBox = LCToolchainProgressBox()

        defer {
            isDownloading = false
            isDownloadPaused = false
            activeDownloadController = nil
            activeCancelHandler = nil
            try? FileManager.default.removeItem(at: workDir)
        }

        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

            let controller = LCToolchainDownloadController(
                url: validatedURL,
                destinationURL: downloadedArchiveURL,
                onProgress: { [weak self] fraction, written, expected in
                    Task { @MainActor [weak self] in
                        guard let self, self.isDownloading, !self.isDownloadPaused else { return }
                        let mapped = 0.02 + max(0, min(1, fraction)) * 0.56
                        let writtenMB = Double(written) / Double(1024 * 1024)
                        if expected > 0 {
                            let expectedMB = Double(expected) / Double(1024 * 1024)
                            self.statusMessage = String(format: "Downloading LCToolchain… %.1f / %.1f MB", writtenMB, expectedMB)
                        } else {
                            self.statusMessage = String(format: "Downloading LCToolchain… %.1f MB", writtenMB)
                        }
                        self.downloadProgress = mapped
                    }
                }
            )
            activeDownloadController = controller
            activeCancelHandler = {
                progressBox.cancel()
                controller.cancel()
            }

            let localArchiveURL = try await withTaskCancellationHandler {
                try await controller.start()
            } onCancel: {
                controller.cancel()
            }
            activeDownloadController = nil
            isDownloadPaused = false
            try Task.checkCancellation()

            // Optional SHA-256 verification (explicitly provided or matched GitHub sidecar .sha256)
            var resolvedExpectedSHA = Self.extractSHA256Hex(from: expectedSHA256)
            if resolvedExpectedSHA == nil, let sidecarString = matchedSidecarSHA256URL,
               let sidecarURL = try? LCAgentEndpointValidator.validate(sidecarString) {
                downloadProgress = 0.60
                statusMessage = "Fetching SHA-256 sidecar…"
                resolvedExpectedSHA = await Self.fetchSidecarSHA256(from: sidecarURL)
            }

            if let expectedHex = resolvedExpectedSHA {
                downloadProgress = 0.62
                statusMessage = "Verifying SHA-256 checksum…"
                let actualHex = try await Task.detached(priority: .userInitiated) {
                    try Self.computeSHA256Hex(ofFileAt: localArchiveURL)
                }.value
                guard actualHex.lowercased() == expectedHex.lowercased() else {
                    throw LCToolchainManagerError.sha256Mismatch(expected: expectedHex, actual: actualHex)
                }
            }

            try Task.checkCancellation()

            let installed = try await installFromArchiveOrDirectory(
                sourceURL: localArchiveURL,
                progressBox: progressBox,
                progressBase: 0.64,
                progressSpan: 0.28
            )
            return installed
        } catch is CancellationError {
            statusMessage = ""
            downloadProgress = 0
            throw CancellationError()
        } catch {
            lastError = error.localizedDescription
            statusMessage = ""
            downloadProgress = 0
            throw error
        }
    }

    func importLocalToolchainArchive(from sourceURL: URL) async throws -> LCToolchainInspection {
        guard !isDownloading else {
            throw LCToolchainManagerError.busy("A toolchain download or import is already in progress.")
        }

        let didStartAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        isDownloading = true
        isDownloadPaused = false
        downloadProgress = 0.04
        statusMessage = "Preparing \(sourceURL.lastPathComponent)…"
        lastError = nil

        let progressBox = LCToolchainProgressBox()
        defer {
            isDownloading = false
            isDownloadPaused = false
            activeCancelHandler = nil
        }

        do {
            return try await installFromArchiveOrDirectory(
                sourceURL: sourceURL,
                progressBox: progressBox,
                progressBase: 0.06,
                progressSpan: 0.84
            )
        } catch is CancellationError {
            statusMessage = ""
            downloadProgress = 0
            throw CancellationError()
        } catch {
            lastError = error.localizedDescription
            statusMessage = ""
            downloadProgress = 0
            throw error
        }
    }

    func resignManagedToolchain() async throws -> LCToolchainInspection {
        guard hasP12SigningCertificate() else {
            let err = LCToolchainManagerError.signingUnavailable(
                "No P12 signing certificate is configured. Import your P12 certificate in LiveContainer Settings before signing LCToolchain."
            )
            lastError = err.localizedDescription
            throw err
        }

        let frameworkURL = Self.managedFrameworkURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: frameworkURL.path, isDirectory: &isDir), isDir.boolValue else {
            let err = LCToolchainManagerError.notInstalled(
                "No managed LCToolchain.framework found at \(frameworkURL.path)."
            )
            lastError = err.localizedDescription
            throw err
        }

        lastError = nil
        statusMessage = "Signing LCToolchain Mach-O binaries with P12…"
        defer {
            if !isDownloading {
                statusMessage = ""
            }
        }

        do {
            try await Self.signToolchainMachOBinaries(in: frameworkURL)
            let updated = refreshInspection()
            LCStudioBuildManager.shared.refreshToolchainAvailability()
            if updated.signatureState == .unsignedOrInvalid {
                let err = LCToolchainManagerError.signingFailed(
                    "Code signing completed, but AMFI signature validation still failed. Check your P12 certificate validity in LiveContainer Settings."
                )
                lastError = err.localizedDescription
                throw err
            }
            return updated
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    func deleteManagedToolchain() throws {
        guard !isDownloading else {
            throw LCToolchainManagerError.busy("Cannot delete the toolchain while a download or import is active.")
        }
        guard !LCStudioBuildManager.shared.isBuilding else {
            throw LCToolchainManagerError.busy("Cannot delete the toolchain while a build is in progress.")
        }

        let fm = FileManager.default
        let frameworkURL = Self.managedFrameworkURL
        if fm.fileExists(atPath: frameworkURL.path) {
            try fm.removeItem(at: frameworkURL)
        }
        let rtCacheDir = Self.compilerRTCacheDirectory
        if fm.fileExists(atPath: rtCacheDir.path) {
            try? fm.removeItem(at: rtCacheDir)
        }

        lastError = nil
        statusMessage = ""
        downloadProgress = 0
        _ = refreshInspection()
        LCStudioBuildManager.shared.refreshToolchainAvailability()
    }

    func pauseDownload() {
        guard isDownloading, let controller = activeDownloadController, !isDownloadPaused else { return }
        isDownloadPaused = true
        statusMessage = "Download paused"
        controller.pause()
    }

    func resumeDownload() {
        guard isDownloading, let controller = activeDownloadController, isDownloadPaused else { return }
        isDownloadPaused = false
        statusMessage = "Resuming LCToolchain download…"
        controller.resume()
    }

    func cancelDownload() {
        isDownloadPaused = false
        activeDownloadController?.cancel()
        activeCancelHandler?()
    }

    // MARK: - ResourceDir & Compiler-RT Resolution

    nonisolated func resolveUnpackedCompilerRTPath(toolchainDir: URL) -> String? {
        Self.resolveUnpackedCompilerRTPath(toolchainDir: toolchainDir)
    }

    nonisolated func resolveResourceDirPath(toolchainDir: URL) -> String? {
        Self.resolveResourceDirPath(toolchainDir: toolchainDir)
    }

    nonisolated static func resolveResourceDirPath(toolchainDir: URL) -> String? {
        let fm = FileManager.default
        let resourceDir = toolchainDir.appendingPathComponent("ResourceDir", isDirectory: true)
        let clangInclude = resourceDir.appendingPathComponent("clang/include", isDirectory: true)
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: clangInclude.path, isDirectory: &isDir), isDir.boolValue {
            return resourceDir.path
        }
        return nil
    }

    nonisolated static func resolveUnpackedCompilerRTPath(toolchainDir: URL) -> String? {
        let fm = FileManager.default
        let resourceDir = toolchainDir.appendingPathComponent("ResourceDir", isDirectory: true)

        // 1. Direct uncompressed libclang_rt.ios.a inside ResourceDir
        let directCandidates = [
            resourceDir.appendingPathComponent("libclang_rt.ios.a"),
            resourceDir.appendingPathComponent("clang/lib/darwin/libclang_rt.ios.a")
        ]
        for candidate in directCandidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
                return candidate.path
            }
        }

        // 2. Compressed libclang_rt.ios.a.lzfse -> unpack into Caches/StudioToolchainRT/libclang_rt.ios.a
        let compressedURL = resourceDir.appendingPathComponent("libclang_rt.ios.a.lzfse")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: compressedURL.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }

        let cacheDir = Self.compilerRTCacheDirectory
        let unpackedURL = cacheDir.appendingPathComponent("libclang_rt.ios.a")
        let stampURL = cacheDir.appendingPathComponent("libclang_rt.ios.a.stamp")
        let expectedStamp = Self.fileStamp(for: compressedURL, fileManager: fm)

        if fm.fileExists(atPath: unpackedURL.path),
           let existingStamp = try? String(contentsOf: stampURL, encoding: .utf8),
           existingStamp == expectedStamp {
            return unpackedURL.path
        }

        do {
            try Self.decompressLZFSEFile(from: compressedURL, to: unpackedURL, fileManager: fm)
            try? expectedStamp.write(to: stampURL, atomically: true, encoding: .utf8)
            return unpackedURL.path
        } catch {
            return nil
        }
    }

    // MARK: - Internal Installation Pipeline

    private func installFromArchiveOrDirectory(
        sourceURL: URL,
        progressBox: LCToolchainProgressBox,
        progressBase: Double,
        progressSpan: Double
    ) async throws -> LCToolchainInspection {
        let managedFrameworkURL = Self.managedFrameworkURL
        let managedDirURL = Self.managedToolchainDirectory

        let tickerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isDownloading else { break }
                if progressBox.isExtracting {
                    let frac = max(0, min(1, progressBox.fractionCompleted))
                    self.downloadProgress = progressBase + frac * (progressSpan * 0.72)
                }
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
        defer { tickerTask.cancel() }

        let installTask = Task.detached(priority: .userInitiated) { [weak self] in
            let fm = FileManager()
            let stagingRoot = fm.temporaryDirectory.appendingPathComponent(
                "LCToolchainStage-\(UUID().uuidString)",
                isDirectory: true
            )
            try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: stagingRoot) }

            var isSourceDir: ObjCBool = false
            let sourceExists = fm.fileExists(atPath: sourceURL.path, isDirectory: &isSourceDir)
            guard sourceExists else {
                throw LCToolchainManagerError.extractionFailed("Source item not found at \(sourceURL.path).")
            }

            let searchRoot: URL
            if isSourceDir.boolValue {
                await MainActor.run { [weak self] in
                    guard let self, self.isDownloading else { return }
                    self.statusMessage = "Copying LCToolchain directory…"
                    self.downloadProgress = progressBase + progressSpan * 0.25
                }
                let copiedDir = stagingRoot.appendingPathComponent(sourceURL.lastPathComponent, isDirectory: true)
                try fm.copyItem(at: sourceURL, to: copiedDir)
                searchRoot = stagingRoot
            } else {
                await MainActor.run { [weak self] in
                    guard let self, self.isDownloading else { return }
                    self.statusMessage = "Extracting \(sourceURL.lastPathComponent)…"
                    self.downloadProgress = progressBase
                }
                progressBox.isExtracting = true
                let extractError = LCExtractArchiveAtPath(
                    sourceURL.path,
                    stagingRoot.path,
                    [.skipUnsafeLinks, .stripLeadingSlashes, .normalizePermissions],
                    progressBox.progress
                )
                progressBox.isExtracting = false

                try Task.checkCancellation()
                if let extractError {
                    throw LCToolchainManagerError.extractionFailed(extractError)
                }
                searchRoot = stagingRoot
            }

            try Task.checkCancellation()

            await MainActor.run { [weak self] in
                guard let self, self.isDownloading else { return }
                self.statusMessage = "Validating LCToolchain.framework…"
                self.downloadProgress = progressBase + progressSpan * 0.76
            }

            guard let locatedFramework = Self.locateFrameworkBundle(in: searchRoot, fileManager: fm) else {
                throw LCToolchainManagerError.invalidFramework(
                    "Archive did not contain LCToolchain.framework (checked direct layout and LCToolchain.xcframework/ios-arm64/LCToolchain.framework)."
                )
            }

            let stagedBinary = locatedFramework.appendingPathComponent("LCToolchain")
            var binIsDir: ObjCBool = false
            guard fm.fileExists(atPath: stagedBinary.path, isDirectory: &binIsDir), !binIsDir.boolValue else {
                throw LCToolchainManagerError.invalidFramework("LCToolchain.framework is missing its main Mach-O binary 'LCToolchain'.")
            }
            guard Self.isValidArm64MachO(at: stagedBinary) else {
                throw LCToolchainManagerError.invalidFramework("'LCToolchain' is not a valid arm64 Mach-O binary.")
            }

            await MainActor.run { [weak self] in
                guard let self, self.isDownloading else { return }
                self.statusMessage = "Installing LCToolchain.framework…"
                self.downloadProgress = progressBase + progressSpan * 0.85
            }

            // Atomic install into Application Support/Toolchain/LCToolchain.framework
            try fm.createDirectory(at: managedDirURL, withIntermediateDirectories: true)
            let backupURL = managedDirURL.appendingPathComponent("LCToolchain.framework.bak-\(UUID().uuidString)", isDirectory: true)
            let hadExisting = fm.fileExists(atPath: managedFrameworkURL.path)
            if hadExisting {
                try fm.moveItem(at: managedFrameworkURL, to: backupURL)
            }
            do {
                try fm.moveItem(at: locatedFramework, to: managedFrameworkURL)
                if hadExisting {
                    try? fm.removeItem(at: backupURL)
                }
            } catch {
                if hadExisting && !fm.fileExists(atPath: managedFrameworkURL.path) {
                    try? fm.moveItem(at: backupURL, to: managedFrameworkURL)
                }
                throw error
            }

            // Refresh unpacked compiler-rt cache if LZFSE archive is present
            await MainActor.run { [weak self] in
                guard let self, self.isDownloading else { return }
                self.statusMessage = "Unpacking compiler runtime (libclang_rt.ios.a)…"
                self.downloadProgress = progressBase + progressSpan * 0.94
            }
            let rtCacheDir = Self.compilerRTCacheDirectory
            if fm.fileExists(atPath: rtCacheDir.path) {
                try? fm.removeItem(at: rtCacheDir)
            }
            _ = Self.resolveUnpackedCompilerRTPath(toolchainDir: managedFrameworkURL)
        }

        activeCancelHandler = {
            progressBox.cancel()
            installTask.cancel()
        }

        try await withTaskCancellationHandler {
            try await installTask.value
        } onCancel: {
            progressBox.cancel()
            installTask.cancel()
        }

        try Task.checkCancellation()

        // Automatically sign Mach-O binaries with P12 if a certificate is configured
        if hasP12SigningCertificate() {
            downloadProgress = 0.94
            statusMessage = "Signing LCToolchain binaries with P12…"
            try await Self.signToolchainMachOBinaries(in: managedFrameworkURL)
        }

        let updated = refreshInspection()
        LCStudioBuildManager.shared.refreshToolchainAvailability()
        downloadProgress = 1.0
        statusMessage = updated.isReadyForOnDeviceBuild
            ? "LCToolchain installed & ready"
            : "LCToolchain installed (P12 signing required)"
        return updated
    }

    // MARK: - Static Inspection & Signature Safety (Nonisolated)

    nonisolated static func inspectToolchain(customPath: String? = nil) -> LCToolchainInspection {
        let fm = FileManager.default
        let resolved = resolveToolchainCandidate(customPath: customPath, fileManager: fm)

        guard let resolved else {
            return LCToolchainInspection(
                location: .notInstalled,
                frameworkPath: nil,
                binaryPath: nil,
                signatureState: .unknown,
                swiftTag: nil,
                builtWithSDKVersion: nil,
                hasSwiftFrontend: false,
                hasClang: false,
                hasLinker: false,
                macroPluginCount: 0,
                hasInProcessPluginServer: false,
                hasMacroOSCompat: false,
                hasResourceDir: false,
                hasCompilerRT: false,
                diskBytes: 0,
                issues: [
                    "On-Device Toolchain (LCToolchain.framework) is not installed. Download a release or import a local archive in Builder → Settings → Toolchain."
                ],
                summary: "Not installed"
            )
        }

        let binaryURL = resolved.binaryURL
        let frameworkURL = resolved.frameworkURL
        let toolchainDir = binaryURL.deletingLastPathComponent()

        var issues: [String] = []
        let metadata = readFrameworkMetadata(in: toolchainDir, fileManager: fm)

        let pluginInventory = inspectPlugins(in: toolchainDir, fileManager: fm)
        let resourceDirPath = resolveResourceDirPath(toolchainDir: toolchainDir)
        let hasResourceDir = resourceDirPath != nil
        let hasCompilerRT = detectCompilerRT(in: toolchainDir, fileManager: fm)
        let diskBytes = directoryOrFileByteSize(at: frameworkURL, fileManager: fm)

        // Check Mach-O validity & code signature BEFORE any dlopen()!
        let signatureState: LCToolchainSignatureState
        let validMachO = isValidArm64MachO(at: binaryURL)
        if !validMachO {
            signatureState = .unsignedOrInvalid
            issues.append("Toolchain binary '\(binaryURL.lastPathComponent)' is not a valid arm64 Mach-O.")
        } else if resolved.location == .embedded {
            signatureState = .embeddedTrusted
        } else {
            let sigCheck = verifyExternalSignatures(
                binaryURL: binaryURL,
                pluginURLs: pluginInventory.allDylibURLs
            )
            signatureState = sigCheck.state
            issues.append(contentsOf: sigCheck.issues)
        }

        // CRITICAL AMFI SAFETY: Only call dlopen/dlsym when embedded or signature-verified!
        var hasSwiftFrontend = false
        var hasClang = false
        var hasLinker = false

        if validMachO && (signatureState == .embeddedTrusted || signatureState == .signedValid) {
            if let handle = dlopen(binaryURL.path, RTLD_LAZY | RTLD_LOCAL | RTLD_NODELETE) {
                hasSwiftFrontend = dlsym(handle, "otc_frontend") != nil
                hasClang = dlsym(handle, "otc_clang") != nil
                hasLinker = dlsym(handle, "otc_link") != nil
                if !hasSwiftFrontend {
                    issues.append("Toolchain binary does not export 'otc_frontend'.")
                }
                if !hasLinker {
                    issues.append("Toolchain binary does not export 'otc_link'.")
                }
            } else {
                let dlErr = dlerror().map { String(cString: $0) } ?? "Unknown dlopen error"
                issues.append("Failed to probe toolchain binary with dlopen: \(dlErr)")
            }
        }

        if !hasResourceDir {
            issues.append("ResourceDir/clang/include not found; C/ObjC standard headers may be incomplete.")
        }
        if !hasCompilerRT {
            issues.append("Compiler runtime (libclang_rt.ios.a / .lzfse) not found in ResourceDir.")
        }

        let summary: String
        switch (resolved.location, signatureState) {
        case (.embedded, .embeddedTrusted):
            summary = hasSwiftFrontend && hasLinker
                ? "Embedded in app bundle (ready)"
                : "Embedded in app bundle (missing compiler symbols)"
        case (.downloaded, .signedValid):
            summary = hasSwiftFrontend && hasLinker
                ? "Installed & P12-signed (ready)"
                : "Installed & signed (missing compiler symbols)"
        case (.custom, .signedValid):
            summary = hasSwiftFrontend && hasLinker
                ? "Custom path & P12-signed (ready)"
                : "Custom path (missing compiler symbols)"
        case (_, .unsignedOrInvalid):
            summary = "Installed, but needs P12 code signing before builds"
        default:
            summary = "Installed (status unknown)"
        }

        return LCToolchainInspection(
            location: resolved.location,
            frameworkPath: frameworkURL.path,
            binaryPath: binaryURL.path,
            signatureState: signatureState,
            swiftTag: metadata.swiftTag,
            builtWithSDKVersion: metadata.builtWithSDKVersion,
            hasSwiftFrontend: hasSwiftFrontend,
            hasClang: hasClang,
            hasLinker: hasLinker,
            macroPluginCount: pluginInventory.macroPluginCount,
            hasInProcessPluginServer: pluginInventory.hasInProcessPluginServer,
            hasMacroOSCompat: pluginInventory.hasMacroOSCompat,
            hasResourceDir: hasResourceDir,
            hasCompilerRT: hasCompilerRT,
            diskBytes: diskBytes,
            issues: issues,
            summary: summary
        )
    }

    /// Lightweight AMFI safety check called by `LCOnDeviceToolchainAdapter` right before `dlopen()`.
    nonisolated static func verifyExternalToolchainReadyForDlopen(binaryPath: String) -> (ok: Bool, reason: String?) {
        let fm = FileManager.default
        let binaryURL = URL(fileURLWithPath: binaryPath)

        if isInsideMainBundle(url: binaryURL) {
            return (true, nil)
        }

        guard isValidArm64MachO(at: binaryURL) else {
            return (false, "On-device toolchain binary '\(binaryURL.lastPathComponent)' is not a valid arm64 Mach-O.")
        }

        let toolchainDir = binaryURL.deletingLastPathComponent()
        let plugins = inspectPlugins(in: toolchainDir, fileManager: fm)
        let check = verifyExternalSignatures(binaryURL: binaryURL, pluginURLs: plugins.allDylibURLs)
        if check.state == .signedValid {
            return (true, nil)
        }

        let hasCert = (LCUtils.certificateData()?.isEmpty == false)
        let detail = check.issues.first ?? "Code signature is missing or invalid."
        if hasCert {
            return (false, "\(detail) Open Builder → Settings → Toolchain and tap Re-Sign with P12 before building.")
        } else {
            return (false, "\(detail) Import a P12 signing certificate in LiveContainer Settings, then open Builder → Settings → Toolchain and tap Re-Sign with P12.")
        }
    }

    // MARK: - Private Helpers

    private struct ResolvedCandidate: Sendable {
        let location: LCToolchainInstallLocation
        let frameworkURL: URL
        let binaryURL: URL
    }

    private struct PluginInventory: Sendable {
        let allDylibURLs: [URL]
        let macroPluginCount: Int
        let hasInProcessPluginServer: Bool
        let hasMacroOSCompat: Bool
    }

    private struct FrameworkMetadata: Sendable {
        let swiftTag: String?
        let builtWithSDKVersion: String?
    }

    private nonisolated static func resolveToolchainCandidate(
        customPath: String?,
        fileManager fm: FileManager
    ) -> ResolvedCandidate? {
        if let rawCustom = customPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCustom.isEmpty {
            let customURL = URL(fileURLWithPath: rawCustom)
            if let resolved = resolveFromExplicitURL(customURL, defaultLocation: .custom, fileManager: fm) {
                return resolved
            }
        }

        // 1. Embedded inside Bundle.main
        var embeddedCandidates: [URL] = []
        if let privateFrameworks = Bundle.main.privateFrameworksURL {
            embeddedCandidates.append(privateFrameworks.appendingPathComponent("LCToolchain.framework/LCToolchain"))
            embeddedCandidates.append(privateFrameworks.appendingPathComponent("libToolchainKit.dylib"))
        }
        let bundleFrameworks = Bundle.main.bundleURL.appendingPathComponent("Frameworks", isDirectory: true)
        embeddedCandidates.append(bundleFrameworks.appendingPathComponent("LCToolchain.framework/LCToolchain"))
        embeddedCandidates.append(bundleFrameworks.appendingPathComponent("libToolchainKit.dylib"))

        for candidate in embeddedCandidates {
            if let resolved = resolveFromExplicitURL(candidate, defaultLocation: .embedded, fileManager: fm) {
                return resolved
            }
        }

        // 2. Managed download directory: Application Support/Toolchain
        let managedDir = managedToolchainDirectory
        let downloadedCandidates = [
            managedDir.appendingPathComponent("LCToolchain.framework/LCToolchain"),
            managedDir.appendingPathComponent("libToolchainKit.dylib")
        ]
        for candidate in downloadedCandidates {
            if let resolved = resolveFromExplicitURL(candidate, defaultLocation: .downloaded, fileManager: fm) {
                return resolved
            }
        }

        // 3. Documents/StudioToolchain
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let docsToolchain = docs.appendingPathComponent("StudioToolchain", isDirectory: true)
            let docCandidates = [
                docsToolchain.appendingPathComponent("LCToolchain.framework/LCToolchain"),
                docsToolchain.appendingPathComponent("libToolchainKit.dylib")
            ]
            for candidate in docCandidates {
                if let resolved = resolveFromExplicitURL(candidate, defaultLocation: .custom, fileManager: fm) {
                    return resolved
                }
            }
        }

        return nil
    }

    private nonisolated static func resolveFromExplicitURL(
        _ url: URL,
        defaultLocation: LCToolchainInstallLocation,
        fileManager fm: FileManager
    ) -> ResolvedCandidate? {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }

        let binaryURL: URL
        let frameworkURL: URL
        if isDir.boolValue {
            let nested = url.appendingPathComponent("LCToolchain")
            var nestedIsDir: ObjCBool = false
            guard fm.fileExists(atPath: nested.path, isDirectory: &nestedIsDir), !nestedIsDir.boolValue else {
                return nil
            }
            binaryURL = nested
            frameworkURL = url
        } else {
            binaryURL = url
            let parent = url.deletingLastPathComponent()
            frameworkURL = parent.pathExtension.lowercased() == "framework" ? parent : url
        }

        let location: LCToolchainInstallLocation = isInsideMainBundle(url: binaryURL) ? .embedded : defaultLocation
        return ResolvedCandidate(location: location, frameworkURL: frameworkURL, binaryURL: binaryURL)
    }

    private nonisolated static func isInsideMainBundle(url: URL) -> Bool {
        let bundlePath = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = bundlePath.hasSuffix("/") ? bundlePath : bundlePath + "/"
        let targetPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        return targetPath.hasPrefix(prefix)
    }

    private nonisolated static func verifyExternalSignatures(
        binaryURL: URL,
        pluginURLs: [URL]
    ) -> (state: LCToolchainSignatureState, issues: [String]) {
        var issues: [String] = []
        let mainValid = binaryURL.path.withCString { checkCodeSignature($0) }
        if !mainValid {
            issues.append("Main binary '\(binaryURL.lastPathComponent)' is unsigned or has an invalid code signature (AMFI would terminate dlopen).")
        }

        var unsignedPlugins: [String] = []
        for pluginURL in pluginURLs {
            let valid = pluginURL.path.withCString { checkCodeSignature($0) }
            if !valid {
                unsignedPlugins.append(pluginURL.lastPathComponent)
            }
        }
        if !unsignedPlugins.isEmpty {
            let preview = unsignedPlugins.prefix(3).joined(separator: ", ")
            let suffix = unsignedPlugins.count > 3 ? " (+\(unsignedPlugins.count - 3) more)" : ""
            issues.append("Plugin dylibs need P12 code signing: \(preview)\(suffix).")
        }

        if mainValid && unsignedPlugins.isEmpty {
            return (.signedValid, issues)
        }
        return (.unsignedOrInvalid, issues)
    }

    private nonisolated static func signToolchainMachOBinaries(in frameworkURL: URL) async throws {
        let targets: [URL] = try await Task.detached(priority: .userInitiated) {
            let fm = FileManager()
            var files: [URL] = []

            let mainBinary = frameworkURL.appendingPathComponent("LCToolchain")
            var mainIsDir: ObjCBool = false
            if fm.fileExists(atPath: mainBinary.path, isDirectory: &mainIsDir),
               !mainIsDir.boolValue,
               Self.isValidArm64MachO(at: mainBinary) {
                files.append(mainBinary)
            }

            // Strictly sign only real Mach-O .dylib files in Plugins/ (NEVER .a, .lzfse, headers, or plists)
            let plugins = Self.inspectPlugins(in: frameworkURL, fileManager: fm)
            for pluginURL in plugins.allDylibURLs where Self.isValidArm64MachO(at: pluginURL) {
                files.append(pluginURL)
            }

            guard !files.isEmpty else {
                throw LCToolchainManagerError.invalidFramework("No signable arm64 Mach-O binaries found inside LCToolchain.framework.")
            }

            for fileURL in files {
                try Task.checkCancellation()
                fileURL.path.withCString { cPath in
                    _ = LCPatchMachOFixupARM64eSlice(cPath)
                }
            }
            return files
        }.value

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            _ = LCUtils.signFiles(with: targets) { success, error in
                if success {
                    continuation.resume()
                } else if let error {
                    continuation.resume(throwing: LCToolchainManagerError.signingFailed(error.localizedDescription))
                } else {
                    continuation.resume(throwing: LCToolchainManagerError.signingFailed("Unknown P12 signing failure."))
                }
            }
        }
    }

    private nonisolated static func inspectPlugins(in toolchainDir: URL, fileManager fm: FileManager) -> PluginInventory {
        let pluginsDir = toolchainDir.appendingPathComponent("Plugins", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(
            at: pluginsDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return PluginInventory(
                allDylibURLs: [],
                macroPluginCount: 0,
                hasInProcessPluginServer: false,
                hasMacroOSCompat: false
            )
        }

        let dylibs = entries
            .filter { url in
                let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                return vals?.isRegularFile == true
                    && vals?.isSymbolicLink != true
                    && url.pathExtension.lowercased() == "dylib"
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let hasServer = dylibs.contains { $0.lastPathComponent == "libSwiftInProcPluginServer.dylib" }
        let hasCompat = dylibs.contains { $0.lastPathComponent == "libMacroOSCompat.dylib" }
        let macroPlugins = dylibs.filter {
            let name = $0.lastPathComponent
            return name != "libSwiftInProcPluginServer.dylib" && name != "libMacroOSCompat.dylib"
        }

        return PluginInventory(
            allDylibURLs: dylibs,
            macroPluginCount: macroPlugins.count,
            hasInProcessPluginServer: hasServer,
            hasMacroOSCompat: hasCompat
        )
    }

    private nonisolated static func detectCompilerRT(in toolchainDir: URL, fileManager fm: FileManager) -> Bool {
        let resourceDir = toolchainDir.appendingPathComponent("ResourceDir", isDirectory: true)
        let candidates = [
            resourceDir.appendingPathComponent("libclang_rt.ios.a"),
            resourceDir.appendingPathComponent("libclang_rt.ios.a.lzfse"),
            resourceDir.appendingPathComponent("clang/lib/darwin/libclang_rt.ios.a")
        ]
        return candidates.contains { url in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
        }
    }

    private nonisolated static func readFrameworkMetadata(in toolchainDir: URL, fileManager fm: FileManager) -> FrameworkMetadata {
        var swiftTag: String?
        var sdkVersion: String?

        let plistURL = toolchainDir.appendingPathComponent("Info.plist")
        if let data = try? Data(contentsOf: plistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            swiftTag = firstNonEmptyString(in: plist, keys: [
                "LCSwiftTag", "SwiftTag", "LCToolchainSwiftTag", "CFBundleShortVersionString", "CFBundleVersion"
            ])
            sdkVersion = firstNonEmptyString(in: plist, keys: [
                "LCBuiltWithSDKVersion", "BuiltWithSDKVersion", "DTSDKName", "DTSDKBuild", "MinimumOSVersion"
            ])
        }

        let jsonCandidates = [
            toolchainDir.appendingPathComponent("ToolchainInfo.json"),
            toolchainDir.appendingPathComponent("manifest.json")
        ]
        for jsonURL in jsonCandidates where fm.fileExists(atPath: jsonURL.path) {
            if let data = try? Data(contentsOf: jsonURL),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if swiftTag == nil {
                    swiftTag = firstNonEmptyString(in: dict, keys: ["swiftTag", "swift_tag", "tag", "version"])
                }
                if sdkVersion == nil {
                    sdkVersion = firstNonEmptyString(in: dict, keys: ["builtWithSDKVersion", "sdkVersion", "sdk_version"])
                }
            }
        }

        return FrameworkMetadata(swiftTag: swiftTag, builtWithSDKVersion: sdkVersion)
    }

    private nonisolated static func firstNonEmptyString(in dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let raw = dict[key] as? String {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }

    private nonisolated static func locateFrameworkBundle(in rootURL: URL, fileManager fm: FileManager) -> URL? {
        var preferredMatch: URL?
        var fallbackMatch: URL?

        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        for case let itemURL as URL in enumerator {
            let vals = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard vals?.isDirectory == true, vals?.isSymbolicLink != true else { continue }
            guard itemURL.lastPathComponent == "LCToolchain.framework" else { continue }

            let binary = itemURL.appendingPathComponent("LCToolchain")
            var binIsDir: ObjCBool = false
            guard fm.fileExists(atPath: binary.path, isDirectory: &binIsDir), !binIsDir.boolValue else {
                continue
            }

            let pathLower = itemURL.path.lowercased()
            // Never pick simulator slices from an xcframework!
            if pathLower.contains("simulator") {
                enumerator.skipDescendants()
                continue
            }

            if pathLower.contains("ios-arm64") {
                preferredMatch = itemURL
                break
            } else if fallbackMatch == nil {
                fallbackMatch = itemURL
            }
            enumerator.skipDescendants()
        }

        if let framework = preferredMatch ?? fallbackMatch {
            return framework
        }

        // Also support flat dylib archives (e.g., ruri1208/appwright's `LiveContainerSwift-Toolchain-dylibs`
        // containing `libToolchainKit.dylib` + optional `Macro/*.dylib` / `Plugins/*.dylib` / `ResourceDir/`).
        return synthesizeFrameworkFromFlatDylibs(in: rootURL, fileManager: fm)
    }

    private nonisolated static func synthesizeFrameworkFromFlatDylibs(in rootURL: URL, fileManager fm: FileManager) -> URL? {
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var mainDylibURL: URL?
        var pluginDylibs: [URL] = []
        var resourceDirURL: URL?

        for case let itemURL as URL in enumerator {
            let vals = try? itemURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if vals?.isSymbolicLink == true { continue }
            let nameLower = itemURL.lastPathComponent.lowercased()

            if vals?.isRegularFile != true {
                if nameLower == "resourcedir" && resourceDirURL == nil {
                    resourceDirURL = itemURL
                }
                continue
            }

            if nameLower == "libtoolchainkit.dylib" || nameLower == "lctoolchain.dylib" {
                if isValidArm64MachO(at: itemURL) {
                    mainDylibURL = itemURL
                }
            } else if itemURL.pathExtension.lowercased() == "dylib",
                      nameLower != "libclang_rt.ios_dynamic.dylib",
                      nameLower != "zsign.dylib",
                      isValidArm64MachO(at: itemURL) {
                pluginDylibs.append(itemURL)
            }
        }

        guard let mainDylibURL else { return nil }

        let syntheticFW = rootURL.appendingPathComponent("LCToolchain.framework", isDirectory: true)
        do {
            try? fm.removeItem(at: syntheticFW)
            try fm.createDirectory(at: syntheticFW, withIntermediateDirectories: true)
            try fm.copyItem(at: mainDylibURL, to: syntheticFW.appendingPathComponent("LCToolchain"))

            if !pluginDylibs.isEmpty {
                let pluginsDir = syntheticFW.appendingPathComponent("Plugins", isDirectory: true)
                try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
                var seenNames: Set<String> = []
                for plugin in pluginDylibs where seenNames.insert(plugin.lastPathComponent).inserted {
                    try fm.copyItem(at: plugin, to: pluginsDir.appendingPathComponent(plugin.lastPathComponent))
                }
            }

            if let resourceDirURL {
                let destRes = syntheticFW.appendingPathComponent("ResourceDir", isDirectory: true)
                try? fm.copyItem(at: resourceDirURL, to: destRes)
            }

            let infoPlist: [String: Any] = [
                "CFBundleIdentifier": "com.livecontainer.studio.toolchain",
                "CFBundleName": "LCToolchain",
                "CFBundleExecutable": "LCToolchain",
                "CFBundlePackageType": "FMWK",
                "CFBundleShortVersionString": "swift-6.4.2-RELEASE",
                "LCSwiftReleaseTag": "swift-6.4.2-RELEASE",
                "MinimumOSVersion": "17.0"
            ]
            if let plistData = try? PropertyListSerialization.data(fromPropertyList: infoPlist, format: .xml, options: 0) {
                try? plistData.write(to: syntheticFW.appendingPathComponent("Info.plist"), options: .atomic)
            }

            return syntheticFW
        } catch {
            return nil
        }
    }

    private nonisolated static func isValidArm64MachO(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let headerData = try? handle.read(upToCount: MemoryLayout<mach_header_64>.size),
              headerData.count >= 4 else {
            return false
        }

        let magic = headerData.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        if magic == MH_MAGIC_64 {
            guard headerData.count >= MemoryLayout<mach_header_64>.size else { return false }
            let cpuType = headerData.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 4, as: cpu_type_t.self)
            }
            return cpuType == CPU_TYPE_ARM64
        }
        if magic == FAT_MAGIC || magic == FAT_CIGAM || magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64 {
            return true
        }
        return false
    }

    private nonisolated static func decompressLZFSEFile(
        from sourceURL: URL,
        to destinationURL: URL,
        fileManager fm: FileManager
    ) throws {
        let destDir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        let tmpURL = destDir.appendingPathComponent("libclang_rt.ios.a.tmp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmpURL) }

        let inputHandle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? inputHandle.close() }

        guard fm.createFile(atPath: tmpURL.path, contents: nil) else {
            throw LCToolchainManagerError.decompressionFailed("Could not create temporary file for unpacked compiler-rt.")
        }
        let outputHandle = try FileHandle(forWritingTo: tmpURL)
        defer { try? outputHandle.close() }

        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }

        guard compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE) != COMPRESSION_STATUS_ERROR else {
            throw LCToolchainManagerError.decompressionFailed("Failed to initialize LZFSE compression stream.")
        }
        defer { compression_stream_destroy(streamPtr) }

        let chunkSize = 64 * 1024
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuffer.deallocate() }

        var reachedEOF = false
        var finished = false

        while !finished {
            let inputChunk: Data
            if !reachedEOF {
                inputChunk = (try inputHandle.read(upToCount: chunkSize)) ?? Data()
                if inputChunk.isEmpty {
                    reachedEOF = true
                }
            } else {
                inputChunk = Data()
            }

            let flags: Int32 = reachedEOF ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0

            try inputChunk.withUnsafeBytes { rawBuf in
                let basePtr = rawBuf.bindMemory(to: UInt8.self).baseAddress
                streamPtr.pointee.src_ptr = basePtr ?? UnsafePointer(dstBuffer)
                streamPtr.pointee.src_size = inputChunk.count

                while true {
                    streamPtr.pointee.dst_ptr = dstBuffer
                    streamPtr.pointee.dst_size = chunkSize

                    let status = compression_stream_process(streamPtr, flags)
                    let produced = chunkSize - streamPtr.pointee.dst_size
                    if produced > 0 {
                        try outputHandle.write(contentsOf: UnsafeBufferPointer(start: dstBuffer, count: produced))
                    }

                    switch status {
                    case COMPRESSION_STATUS_OK:
                        if streamPtr.pointee.src_size == 0 && streamPtr.pointee.dst_size > 0 {
                            return
                        }
                        if streamPtr.pointee.src_size == 0 && !reachedEOF {
                            return
                        }
                    case COMPRESSION_STATUS_END:
                        finished = true
                        return
                    default:
                        throw LCToolchainManagerError.decompressionFailed("Corrupt LZFSE stream in \(sourceURL.lastPathComponent).")
                    }
                }
            }
        }

        try outputHandle.close()
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        try fm.moveItem(at: tmpURL, to: destinationURL)
    }

    private nonisolated static func fileStamp(for url: URL, fileManager fm: FileManager) -> String {
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(url.path)|\(size)|\(Int64(mtime))"
    }

    private nonisolated static func computeSHA256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 256 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func extractSHA256Hex(from raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let token = trimmed.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? trimmed
        let hexChars = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        guard token.count == 64, token.unicodeScalars.allSatisfy({ hexChars.contains($0) }) else {
            return nil
        }
        return token.lowercased()
    }

    private nonisolated static func fetchSidecarSHA256(from url: URL) async -> String? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.httpAdditionalHeaders = ["User-Agent": "LiveContainerStudio/1.0 (iOS; LiveContainer)"]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        guard let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              data.count <= 4096,
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return extractSHA256Hex(from: text)
    }

    private nonisolated static func stripArchiveExtension(_ lowerName: String) -> String {
        for suffix in [".tar.xz", ".tar.gz", ".tgz", ".zip"] {
            if lowerName.hasSuffix(suffix) {
                return String(lowerName.dropLast(suffix.count))
            }
        }
        return lowerName
    }

    private nonisolated static func directoryOrFileByteSize(at url: URL, fileManager fm: FileManager) -> Int64 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }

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
            guard let vals = try? itemURL.resourceValues(forKeys: keys),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true,
                  let size = vals.fileSize else {
                continue
            }
            total += Int64(size)
        }
        return total
    }
}

// MARK: - GitHub API DTOs

private struct GitHubReleasePayload: Decodable, Sendable {
    let tagName: String
    let name: String?
    let draft: Bool
    let publishedAt: String?
    let assets: [GitHubAssetPayload]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case draft
        case publishedAt = "published_at"
        case assets
    }
}

private struct GitHubAssetPayload: Decodable, Sendable {
    let id: Int64
    let name: String
    let size: Int64
    let browserDownloadURL: String

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case size
        case browserDownloadURL = "browser_download_url"
    }
}

// MARK: - Thread-Safe Extraction Progress Box

private final class LCToolchainProgressBox: @unchecked Sendable {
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

// MARK: - Streaming Pause / Resume Download Controller

private final class LCToolchainDownloadController: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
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
            fraction = min(0.95, Double(totalBytesWritten) / Double(150 * 1024 * 1024))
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
            cont?.resume(throwing: LCToolchainManagerError.networkError(
                "Server returned HTTP \(http.statusCode) for \(originalURL.lastPathComponent)."
            ))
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
            cont?.resume(throwing: LCToolchainManagerError.extractionFailed(
                "Failed to save downloaded toolchain: \(error.localizedDescription)"
            ))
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
            cont?.resume(throwing: LCToolchainManagerError.networkError(error.localizedDescription))
        }
    }
}
