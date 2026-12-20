//
//  LCToolchainManager.swift
//  LiveContainerSwiftUI
//
//  Manages the on-device Swift + Clang + ld64.lld compiler framework
//  (`LCToolchain.framework`): observed state, GitHub Releases discovery,
//  P12 re-signing, deletion, download pause/resume/cancel controls, and
//  ResourceDir / compiler-rt resolution.
//

import Foundation
import Observation

// MARK: - Public Contract Models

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
    var isDownloading: Bool = false
    var isDownloadPaused: Bool = false
    var downloadProgress: Double = 0
    var statusMessage: String = ""
    var lastError: String? = nil
    private(set) var availableReleases: [LCToolchainReleaseAsset] = []
    private(set) var isFetchingReleases: Bool = false

    @ObservationIgnored var activeDownloadController: LCResumableDownloadController?
    @ObservationIgnored var activeCancelHandler: (@Sendable () -> Void)?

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

    // MARK: - Sign, Delete & Download Controls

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

    private nonisolated static func stripArchiveExtension(_ lowerName: String) -> String {
        for suffix in [".tar.xz", ".tar.gz", ".tgz", ".zip"] {
            if lowerName.hasSuffix(suffix) {
                return String(lowerName.dropLast(suffix.count))
            }
        }
        return lowerName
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
