//
//  LCStudioCompilerProtocol.swift
//  LiveContainerSwiftUI
//
//  Build error definitions, toolchain availability detection, compile options,
//  and the `LCStudioCompilerAdapter` protocol.
//

import Foundation

// MARK: - Build Errors

enum LCStudioBuildError: LocalizedError, Sendable {
    case projectNotFound(String)
    case buildAlreadyInProgress
    case noBuildArtifact(String)
    case invalidExecutable(String)
    case patchedDylibExecutableRejected
    case remoteBuilderNotConfigured
    case remoteBuilderFailed(String)
    case packagingFailed(String)
    case importFailed(String)
    case invalidGitHubURL(String)
    case installFailed(String)

    var errorDescription: String? {
        switch self {
        case .projectNotFound(let id):
            return "Studio project '\(id)' was not found."
        case .buildAlreadyInProgress:
            return "Another Studio build is already in progress."
        case .noBuildArtifact(let detail):
            return "No compiled build artifact available: \(detail)"
        case .invalidExecutable(let detail):
            return "Invalid Mach-O executable: \(detail)"
        case .patchedDylibExecutableRejected:
            return "Refused to export standalone IPA: main executable is MH_DYLIB (LiveContainer-patched) instead of pristine MH_EXECUTE. Rebuild the project cleanly before exporting."
        case .remoteBuilderNotConfigured:
            return "Remote Mac Xcode Builder URL is not configured. Open Builder → Settings → Toolchain to set a LAN/HTTPS builder URL."
        case .remoteBuilderFailed(let detail):
            return "Remote builder failed: \(detail)"
        case .packagingFailed(let detail):
            return "Bundle/IPA packaging failed: \(detail)"
        case .importFailed(let detail):
            return "Project import failed: \(detail)"
        case .invalidGitHubURL(let detail):
            return "Invalid GitHub repository URL: \(detail)"
        case .installFailed(let detail):
            return "Compiled app installation failed: \(detail)"
        }
    }
}

// MARK: - Toolchain Availability & Compiler Adapter Protocol

struct LCStudioToolchainAvailability: Equatable, Sendable {
    let onDeviceFrameworkPresent: Bool
    let onDevicePath: String?
    let description: String

    static func detect() -> LCStudioToolchainAvailability {
        let fm = FileManager.default
        var candidateURLs: [URL] = []

        if let privateFrameworks = Bundle.main.privateFrameworksURL {
            candidateURLs.append(privateFrameworks.appendingPathComponent("LCToolchain.framework/LCToolchain"))
            candidateURLs.append(privateFrameworks.appendingPathComponent("libToolchainKit.dylib"))
        }

        let bundleFrameworks = Bundle.main.bundleURL.appendingPathComponent("Frameworks", isDirectory: true)
        candidateURLs.append(bundleFrameworks.appendingPathComponent("LCToolchain.framework/LCToolchain"))
        candidateURLs.append(bundleFrameworks.appendingPathComponent("libToolchainKit.dylib"))

        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let toolchainDir = appSupport.appendingPathComponent("Toolchain", isDirectory: true)
            candidateURLs.append(toolchainDir.appendingPathComponent("LCToolchain.framework/LCToolchain"))
            candidateURLs.append(toolchainDir.appendingPathComponent("libToolchainKit.dylib"))
        }

        if let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let docsToolchainDir = documents.appendingPathComponent("StudioToolchain", isDirectory: true)
            candidateURLs.append(docsToolchainDir.appendingPathComponent("LCToolchain.framework/LCToolchain"))
            candidateURLs.append(docsToolchainDir.appendingPathComponent("libToolchainKit.dylib"))
        }

        for candidate in candidateURLs {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
                return LCStudioToolchainAvailability(
                    onDeviceFrameworkPresent: true,
                    onDevicePath: candidate.path,
                    description: "On-Device Toolchain (LCToolchain) available (\(candidate.lastPathComponent))."
                )
            }
        }

        return LCStudioToolchainAvailability(
            onDeviceFrameworkPresent: false,
            onDevicePath: nil,
            description: "On-Device Toolchain (LCToolchain) is not installed. Download or import it in Builder → Settings → Toolchain, install LiveContainer+Studio.ipa, or configure Remote Mac Builder."
        )
    }
}

struct LCStudioCompileOptions: Sendable {
    var clean: Bool = false
    var maxCompileJobsOverride: Int? = nil
    var lowMemoryMode: Bool = false
    var effectiveCompileJobs: Int = 1
    var customToolchainPath: String? = nil
    var customRemoteURL: String? = nil
    var onProgress: (@Sendable (Double, String) -> Void)? = nil
}

protocol LCStudioCompilerAdapter: Sendable {
    var name: String { get }
    func compile(
        project: LCStudioProjectInfo,
        projectDir: URL,
        settings: LCStudioBuildSettings,
        sdk: LCInstalledSDK?,
        options: LCStudioCompileOptions
    ) async throws -> LCStudioBuildResult
}

extension LCStudioCompilerAdapter {
    func compile(
        project: LCStudioProjectInfo,
        projectDir: URL,
        settings: LCStudioBuildSettings,
        sdk: LCInstalledSDK?
    ) async throws -> LCStudioBuildResult {
        try await compile(
            project: project,
            projectDir: projectDir,
            settings: settings,
            sdk: sdk,
            options: LCStudioCompileOptions()
        )
    }
}
