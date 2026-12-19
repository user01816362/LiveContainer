//
//  LCStudioToolchain.swift
//  LiveContainerSwiftUI
//
//  Compiler adapter seam (on-device dynamic `LCToolchain.framework` + LAN/HTTPS
//  Remote Mac Xcode Builder), pristine `MH_EXECUTE` bundle packager & standalone
//  IPA exporter, project ZIP/GitHub import-export, and `@MainActor @Observable`
//  `LCStudioBuildManager` conforming to `LCAgentBuildBridge`.
//

import Darwin
import Foundation
import MachO
import Observation
import os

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

// MARK: - On-Device Dynamic Toolchain Adapter

struct LCOnDeviceToolchainAdapter: LCStudioCompilerAdapter {
    let name = "On-Device Toolchain"

    private typealias OTCToolEntry = @convention(c) (Int32, UnsafePointer<UnsafePointer<CChar>?>?) -> Int32
    private typealias OTCToolEntryV3 = @convention(c) (Int32, UnsafePointer<UnsafePointer<CChar>?>?, UnsafePointer<CChar>?) -> Int32
    private typealias OTCLinkCanRunAgainFn = @convention(c) () -> Int32
    private typealias OTCABIVersionFn = @convention(c) () -> Int32

    private enum OTCToolInvoker {
        case v2(OTCToolEntry)
        case v3(OTCToolEntryV3, stripLeadingToolName: Bool)
    }

    private struct MacroPluginConfig: Sendable {
        let inProcessServerPath: String?
        let pluginsDirectoryPath: String?
        let standalonePluginPaths: [String]
        let macroOSCompatPath: String?

        var cacheKeyTokens: [String] {
            var tokens: [String] = []
            if let inProcessServerPath { tokens.append("srv:\(inProcessServerPath)") }
            if let pluginsDirectoryPath { tokens.append("dir:\(pluginsDirectoryPath)") }
            tokens.append(contentsOf: standalonePluginPaths)
            if let macroOSCompatPath { tokens.append("compat:\(macroOSCompatPath)") }
            return tokens
        }
    }

    private static let executionQueue = DispatchQueue(
        label: "com.livecontainer.studio.ondevice-toolchain",
        qos: .userInitiated
    )

    func compile(
        project: LCStudioProjectInfo,
        projectDir: URL,
        settings: LCStudioBuildSettings,
        sdk: LCInstalledSDK?,
        options: LCStudioCompileOptions = LCStudioCompileOptions()
    ) async throws -> LCStudioBuildResult {
        let startTime = Date()
        let memBefore = LCBuilderGlobalPreferences.currentFootprintBytes()
        let availability = LCStudioToolchainAvailability.detect()

        let resolvedDylibPath: String? = {
            if let custom = options.customToolchainPath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !custom.isEmpty {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: custom, isDirectory: &isDir), !isDir.boolValue {
                    return custom
                }
            }
            return availability.onDevicePath
        }()

        guard let dylibPath = resolvedDylibPath else {
            let guidance = """
            On-Device Toolchain (LCToolchain) is not installed.

            Choose an option to build projects:
            1. Download On-Device Toolchain (LCToolchain):
               Open Builder → Settings → Toolchain to check GitHub Releases or import LCToolchain.framework.zip, then sign it with your P12 certificate.
            2. Install LiveContainer+Studio.ipa:
               Use the LiveContainer+Studio.ipa build that embeds LCToolchain.framework directly.
            3. Remote Mac Xcode Builder:
               Open Builder → Settings → Toolchain, copy the Mac Companion Server Python script, run it on any Mac with Xcode on your LAN, and enter its `http://<mac-ip>:8787` URL.
            """
            let diag = LCStudioDiagnostic(
                severity: .error,
                message: "On-Device Toolchain (LCToolchain) is not installed. Download it in Builder → Settings → Toolchain, install LiveContainer+Studio.ipa, or configure Remote Mac Builder."
            )
            return LCStudioBuildResult(
                projectId: project.id,
                succeeded: false,
                durationSeconds: Date().timeIntervalSince(startTime),
                backendUsed: name,
                sdkVersion: sdk?.version ?? settings.sdkVersion,
                minimumIOSVersion: settings.minimumIOSVersion,
                diagnostics: [diag],
                rawLog: guidance,
                memoryBeforeBytes: memBefore,
                memoryAfterBytes: LCBuilderGlobalPreferences.currentFootprintBytes()
            )
        }

        guard let sdk else {
            let msg = "No iOS SDK installed or resolved for SDK \(settings.sdkVersion). Open Builder → SDKs to download or import an iPhoneOS .sdk.zip archive."
            return LCStudioBuildResult(
                projectId: project.id,
                succeeded: false,
                durationSeconds: Date().timeIntervalSince(startTime),
                backendUsed: name,
                sdkVersion: settings.sdkVersion,
                minimumIOSVersion: settings.minimumIOSVersion,
                diagnostics: [LCStudioDiagnostic(severity: .error, message: msg)],
                rawLog: msg,
                memoryBeforeBytes: memBefore,
                memoryAfterBytes: LCBuilderGlobalPreferences.currentFootprintBytes()
            )
        }

        try Task.checkCancellation()

        let moduleCacheURL = await MainActor.run {
            LCSDKManager.shared.moduleCacheURL(for: sdk.version)
        }

        let adapterName = self.name
        let result: LCStudioBuildResult = try await withCheckedThrowingContinuation { continuation in
            Self.executionQueue.async {
                let result = Self.executeSynchronously(
                    adapterName: adapterName,
                    dylibPath: dylibPath,
                    project: project,
                    projectDir: projectDir,
                    settings: settings,
                    sdk: sdk,
                    moduleCacheURL: moduleCacheURL,
                    options: options,
                    memBefore: memBefore,
                    startTime: startTime
                )
                continuation.resume(returning: result)
            }
        }
        try Task.checkCancellation()
        return result
    }

    private struct CollectedSources: Sendable {
        let swiftFiles: [URL]
        let cFamilyFiles: [URL]
        var hasCppSources: Bool {
            cFamilyFiles.contains { ["cpp", "cc", "cxx", "mm"].contains($0.pathExtension.lowercased()) }
        }
    }

    private static func executeSynchronously(
        adapterName: String,
        dylibPath: String,
        project: LCStudioProjectInfo,
        projectDir: URL,
        settings: LCStudioBuildSettings,
        sdk: LCInstalledSDK,
        moduleCacheURL: URL,
        options: LCStudioCompileOptions,
        memBefore: UInt64,
        startTime: Date
    ) -> LCStudioBuildResult {
        let fm = FileManager.default
        let minOS = settings.minimumIOSVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? project.minimumIOSVersion
            : settings.minimumIOSVersion
        let effectiveJobs = max(1, min(options.effectiveCompileJobs, 4))
        let lowMem = options.lowMemoryMode || settings.lowMemoryMode
        let optLevel = settings.resolvedOptimizationLevel

        var phaseTimings: [LCStudioPhaseTiming] = []
        var cachedObjectCount = 0
        var compiledFileCount = 0

        func fail(_ message: String, rawLog: String? = nil) -> LCStudioBuildResult {
            let fullLog = rawLog ?? message
            var diagnostics = LCDiagnosticsParser.parse(fullLog, projectRootPath: projectDir.path)
            if !diagnostics.contains(where: { $0.severity == .error }) {
                diagnostics.insert(LCStudioDiagnostic(severity: .error, message: message), at: 0)
            }
            return LCStudioBuildResult(
                projectId: project.id,
                succeeded: false,
                durationSeconds: Date().timeIntervalSince(startTime),
                backendUsed: adapterName,
                sdkVersion: sdk.version,
                minimumIOSVersion: minOS,
                diagnostics: diagnostics,
                rawLog: fullLog,
                phaseTimings: phaseTimings,
                memoryBeforeBytes: memBefore,
                memoryAfterBytes: LCBuilderGlobalPreferences.currentFootprintBytes(),
                cachedObjectCount: cachedObjectCount,
                compiledFileCount: compiledFileCount
            )
        }

        let prepareStart = Date()
        options.onProgress?(0.05, "Preparing sources and incremental cache…")

        let sources = collectProjectSources(
            in: projectDir,
            includeTests: settings.targetType == .swiftTests,
            fileManager: fm
        )
        guard !sources.swiftFiles.isEmpty || !sources.cFamilyFiles.isEmpty else {
            return fail("No .swift, .c, .m, .mm, or .cpp source files found in project '\(project.name)'.")
        }

        // AMFI safety check: never dlopen() an unsigned external binary or plugin dylib
        let signatureGuard = LCToolchainManager.verifyExternalToolchainReadyForDlopen(binaryPath: dylibPath)
        guard signatureGuard.ok else {
            return fail(signatureGuard.reason ?? "On-Device Toolchain (LCToolchain) is unsigned or has an invalid code signature. Open Builder → Settings → Toolchain and tap Re-Sign with P12.")
        }

        let toolchainDir = URL(fileURLWithPath: dylibPath).deletingLastPathComponent()
        let resourceDirPath = LCToolchainManager.resolveResourceDirPath(toolchainDir: toolchainDir)
        let compilerRTPath = LCToolchainManager.resolveUnpackedCompilerRTPath(toolchainDir: toolchainDir)
        let pluginConfig = discoverMacroPluginConfig(toolchainDir: toolchainDir, fileManager: fm)

        if let macroCompatPath = pluginConfig.macroOSCompatPath {
            _ = dlopen(macroCompatPath, RTLD_NOW | RTLD_GLOBAL | RTLD_NODELETE)
        }

        guard let handle = dlopen(dylibPath, RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE) else {
            let dlErr = dlerror().map { String(cString: $0) } ?? "Unknown dlopen failure"
            return fail("Failed to load on-device toolchain at '\(dylibPath)': \(dlErr)")
        }

        guard let frontendSym = dlsym(handle, "otc_frontend"),
              let linkSym = dlsym(handle, "otc_link") else {
            let dlErr = dlerror().map { String(cString: $0) } ?? "Missing otc_frontend / otc_link symbols"
            return fail("On-device toolchain binary is missing required C symbols (otc_frontend / otc_link): \(dlErr)")
        }

        let otcLinkCanRunAgain: OTCLinkCanRunAgainFn? = dlsym(handle, "otc_link_can_run_again").map {
            unsafeBitCast($0, to: OTCLinkCanRunAgainFn.self)
        }
        let abiVersion: Int32 = {
            if let abiSym = dlsym(handle, "otc_abi_version") {
                return unsafeBitCast(abiSym, to: OTCABIVersionFn.self)()
            }
            // Appwright's prebuilt `libToolchainKit.a` / `ruri1208/appwright` dylib exports
            // 3-arg `(argc, argv, logPath)` `otc_frontend`/`otc_link` + `otc_link_can_run_again`
            // (without `otc_clang` or `otc_abi_version`).
            if otcLinkCanRunAgain != nil && dlsym(handle, "otc_clang") == nil {
                return 3
            }
            return 2
        }()

        let otcFrontend: OTCToolInvoker = abiVersion >= 3
            ? .v3(unsafeBitCast(frontendSym, to: OTCToolEntryV3.self), stripLeadingToolName: true)
            : .v2(unsafeBitCast(frontendSym, to: OTCToolEntry.self))
        let otcLink: OTCToolInvoker = abiVersion >= 3
            ? .v3(unsafeBitCast(linkSym, to: OTCToolEntryV3.self), stripLeadingToolName: true)
            : .v2(unsafeBitCast(linkSym, to: OTCToolEntry.self))
        let otcClang: OTCToolInvoker? = dlsym(handle, "otc_clang").map { sym in
            abiVersion >= 3
                ? .v3(unsafeBitCast(sym, to: OTCToolEntryV3.self), stripLeadingToolName: false)
                : .v2(unsafeBitCast(sym, to: OTCToolEntry.self))
        }

        if options.clean {
            LCStudioIncrementalCache.clearCache(in: projectDir, fileManager: fm)
        }

        let buildDir = projectDir.appendingPathComponent(".build", isDirectory: true)
        let objDir = buildDir.appendingPathComponent("obj", isDirectory: true)
        var extraHeaderDirs: [URL] = []
        do {
            try fm.createDirectory(at: objDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: moduleCacheURL, withIntermediateDirectories: true)
            if settings.targetType == .moduleDylib {
                let hookIncludeDir = try LCStudioArtifactPackager.materializeModuleHookHeaders(in: projectDir, fileManager: fm)
                extraHeaderDirs.append(hookIncludeDir)
            }
        } catch {
            return fail("Failed to prepare build or module cache directory: \(error.localizedDescription)")
        }

        let bridgingHeaderURL = resolveBridgingHeader(settings.bridgingHeaderPath, in: projectDir, fileManager: fm)
        phaseTimings.append(LCStudioPhaseTiming(id: "prepare", name: "Prepare", durationSeconds: Date().timeIntervalSince(prepareStart)))

        let moduleName = LCStudioBundlePackager.makeExecutableName(from: project.name)
        var allObjectURLs: [URL] = []
        var activeCacheKeys = Set<String>()
        var newlyCompiledEntries: [LCIncrementalObjectEntry] = []
        var combinedLog = ""

        // 1. Compile C / Objective-C / C++ / Objective-C++ sources via optional `otc_clang`
        if !sources.cFamilyFiles.isEmpty {
            let cStart = Date()
            guard let otcClang else {
                return fail("Project contains C/ObjC/C++ sources, but the installed on-device toolchain does not export `otc_clang`. Switch to Remote Mac Xcode Builder or update LCToolchain.framework.")
            }

            let cFlagsKey = LCStudioIncrementalCache.hashFlags([
                optLevel.clangFlag,
                lowMem ? "lowmem" : "stdmem",
                minOS,
                sdk.version,
                settings.targetType.rawValue,
                resourceDirPath ?? "",
            ] + settings.customCompilationConditions + settings.cFlags)

            let cPlan = LCStudioIncrementalCache.planPerFileCompilation(
                sourceFiles: sources.cFamilyFiles,
                projectDir: projectDir,
                objDir: objDir,
                flagsHash: cFlagsKey,
                sdkVersion: sdk.version,
                clean: options.clean,
                extraHeaderDirs: extraHeaderDirs,
                fileManager: fm
            )
            cachedObjectCount += cPlan.cachedCount
            activeCacheKeys.formUnion(cPlan.activeRelativePaths)
            allObjectURLs.append(contentsOf: cPlan.allObjectURLs)

            combinedLog += "=== clang (\(sdk.displayName), arm64-apple-ios\(minOS)) [compile: \(cPlan.compileCount), cached: \(cPlan.cachedCount)] ===\n"
            for (idx, cFile) in cPlan.filesToCompile.enumerated() {
                let relPath = LCStudioIncrementalCache.relativePath(of: cFile, inside: projectDir)
                guard let objURL = cPlan.objectURLByRelativePath[relPath] else { continue }
                try? fm.removeItem(at: objURL)

                let frac = 0.10 + (Double(idx) / Double(max(1, cPlan.filesToCompile.count))) * 0.25
                options.onProgress?(frac, "Compiling \(cFile.lastPathComponent)…")

                let clangArgs = buildClangArguments(
                    sourceFile: cFile,
                    objectFileURL: objURL,
                    projectDir: projectDir,
                    extraHeaderDirs: extraHeaderDirs,
                    resourceDirPath: resourceDirPath,
                    settings: settings,
                    optLevel: optLevel,
                    lowMemoryMode: lowMem,
                    minOS: minOS,
                    sdk: sdk
                )
                let (cExit, cOut) = invokeCapturingStdIO(entry: otcClang, arguments: clangArgs)
                if !cOut.isEmpty {
                    combinedLog += cOut
                    if !combinedLog.hasSuffix("\n") { combinedLog += "\n" }
                }
                guard cExit == 0, fm.fileExists(atPath: objURL.path) else {
                    phaseTimings.append(LCStudioPhaseTiming(id: "compile_c", name: "Compile C/ObjC/C++", durationSeconds: Date().timeIntervalSince(cStart)))
                    return fail("Clang compilation failed for \(relPath) with exit code \(cExit).", rawLog: combinedLog)
                }
                compiledFileCount += 1
                if let entry = cPlan.pendingEntriesByRelativePath[relPath] {
                    newlyCompiledEntries.append(entry)
                }
            }
            phaseTimings.append(LCStudioPhaseTiming(id: "compile_c", name: "Compile C/ObjC/C++", durationSeconds: Date().timeIntervalSince(cStart)))
        }

        // 2. Compile Swift sources via `otc_frontend`
        if !sources.swiftFiles.isEmpty {
            let swiftStart = Date()
            let useWMO = !lowMem && sources.swiftFiles.count > 1

            let swiftFlagsKey = LCStudioIncrementalCache.hashFlags([
                optLevel.swiftFlag,
                lowMem ? "lowmem" : "stdmem",
                useWMO ? "wmo" : "perfile",
                settings.swiftLanguageVersion,
                settings.strictConcurrency,
                minOS,
                sdk.version,
                settings.targetType.rawValue,
                bridgingHeaderURL?.path ?? "",
                resourceDirPath ?? "",
            ] + settings.customCompilationConditions + settings.swiftFlags + pluginConfig.cacheKeyTokens)

            if useWMO {
                let objectFileURL = objDir.appendingPathComponent("\(moduleName).o")
                let wmoCache = LCStudioIncrementalCache.evaluateSwiftWMOCache(
                    swiftFiles: sources.swiftFiles,
                    projectDir: projectDir,
                    objectURL: objectFileURL,
                    flagsHash: swiftFlagsKey,
                    sdkVersion: sdk.version,
                    clean: options.clean,
                    extraHeaderDirs: extraHeaderDirs,
                    bridgingHeaderURL: bridgingHeaderURL,
                    fileManager: fm
                )
                activeCacheKeys.insert(LCStudioIncrementalCache.swiftWMOCacheKey)
                allObjectURLs.append(objectFileURL)

                if wmoCache.isHit {
                    cachedObjectCount += sources.swiftFiles.count
                    combinedLog += "=== swift-frontend (\(sdk.displayName)) [cached WMO: \(sources.swiftFiles.count) file(s)] ===\n"
                    options.onProgress?(0.65, "Reusing cached Swift object…")
                } else {
                    try? fm.removeItem(at: objectFileURL)
                    options.onProgress?(0.40, "Compiling \(sources.swiftFiles.count) Swift file(s)…")
                    let frontendArgs = buildFrontendArguments(
                        moduleName: moduleName,
                        swiftFiles: sources.swiftFiles,
                        primaryFile: nil,
                        objectFileURL: objectFileURL,
                        settings: settings,
                        optLevel: optLevel,
                        lowMemoryMode: lowMem,
                        compileJobs: effectiveJobs,
                        minOS: minOS,
                        sdk: sdk,
                        moduleCacheURL: moduleCacheURL,
                        extraHeaderDirs: extraHeaderDirs,
                        bridgingHeaderURL: bridgingHeaderURL,
                        resourceDirPath: resourceDirPath,
                        pluginConfig: pluginConfig
                    )
                    combinedLog += "=== swift-frontend (\(sdk.displayName), arm64-apple-ios\(minOS), jobs=\(effectiveJobs)) ===\n"
                    let (compileExit, compileOutput) = invokeCapturingStdIO(entry: otcFrontend, arguments: frontendArgs)
                    if !compileOutput.isEmpty {
                        combinedLog += compileOutput
                        if !combinedLog.hasSuffix("\n") { combinedLog += "\n" }
                    }
                    guard compileExit == 0, fm.fileExists(atPath: objectFileURL.path) else {
                        phaseTimings.append(LCStudioPhaseTiming(id: "compile_swift", name: "Compile Swift", durationSeconds: Date().timeIntervalSince(swiftStart)))
                        return fail("Swift compilation failed with exit code \(compileExit).", rawLog: combinedLog)
                    }
                    compiledFileCount += sources.swiftFiles.count
                    newlyCompiledEntries.append(wmoCache.entry)
                }
            } else {
                // Per-file Swift compilation (low-memory mode or single file): skips -g and WMO in lowMemoryMode.
                let swiftPlan = LCStudioIncrementalCache.planPerFileCompilation(
                    sourceFiles: sources.swiftFiles,
                    projectDir: projectDir,
                    objDir: objDir,
                    flagsHash: swiftFlagsKey,
                    sdkVersion: sdk.version,
                    clean: options.clean,
                    extraHeaderDirs: extraHeaderDirs,
                    bridgingHeaderURL: bridgingHeaderURL,
                    fileManager: fm
                )
                cachedObjectCount += swiftPlan.cachedCount
                activeCacheKeys.formUnion(swiftPlan.activeRelativePaths)
                allObjectURLs.append(contentsOf: swiftPlan.allObjectURLs)

                combinedLog += "=== swift-frontend (\(sdk.displayName), arm64-apple-ios\(minOS), lowMem=\(lowMem)) [compile: \(swiftPlan.compileCount), cached: \(swiftPlan.cachedCount)] ===\n"
                for (idx, swiftFile) in swiftPlan.filesToCompile.enumerated() {
                    let relPath = LCStudioIncrementalCache.relativePath(of: swiftFile, inside: projectDir)
                    guard let objURL = swiftPlan.objectURLByRelativePath[relPath] else { continue }
                    try? fm.removeItem(at: objURL)

                    let frac = 0.35 + (Double(idx) / Double(max(1, swiftPlan.filesToCompile.count))) * 0.35
                    options.onProgress?(frac, "Compiling \(swiftFile.lastPathComponent)…")

                    let frontendArgs = buildFrontendArguments(
                        moduleName: moduleName,
                        swiftFiles: sources.swiftFiles,
                        primaryFile: sources.swiftFiles.count > 1 ? swiftFile : nil,
                        objectFileURL: objURL,
                        settings: settings,
                        optLevel: optLevel,
                        lowMemoryMode: lowMem,
                        compileJobs: effectiveJobs,
                        minOS: minOS,
                        sdk: sdk,
                        moduleCacheURL: moduleCacheURL,
                        extraHeaderDirs: extraHeaderDirs,
                        bridgingHeaderURL: bridgingHeaderURL,
                        resourceDirPath: resourceDirPath,
                        pluginConfig: pluginConfig
                    )
                    let (compileExit, compileOutput) = invokeCapturingStdIO(entry: otcFrontend, arguments: frontendArgs)
                    if !compileOutput.isEmpty {
                        combinedLog += compileOutput
                        if !combinedLog.hasSuffix("\n") { combinedLog += "\n" }
                    }
                    guard compileExit == 0, fm.fileExists(atPath: objURL.path) else {
                        phaseTimings.append(LCStudioPhaseTiming(id: "compile_swift", name: "Compile Swift", durationSeconds: Date().timeIntervalSince(swiftStart)))
                        return fail("Swift compilation failed for \(relPath) with exit code \(compileExit).", rawLog: combinedLog)
                    }
                    compiledFileCount += 1
                    if let entry = swiftPlan.pendingEntriesByRelativePath[relPath] {
                        newlyCompiledEntries.append(entry)
                    }
                }
            }
            phaseTimings.append(LCStudioPhaseTiming(id: "compile_swift", name: "Compile Swift", durationSeconds: Date().timeIntervalSince(swiftStart)))
        }

        if !newlyCompiledEntries.isEmpty || options.clean {
            LCStudioIncrementalCache.commitEntries(
                newlyCompiledEntries,
                retaining: activeCacheKeys,
                in: projectDir,
                fileManager: fm
            )
        }

        // 3. Link via `otc_link` (`ld64.lld`)
        if let canRunAgain = otcLinkCanRunAgain, canRunAgain() == 0 {
            return fail(
                "On-device linker (ld64.lld) cannot run again in this process session. Relaunch LiveContainer to reset linker state, or switch to Remote Mac Builder in Builder → Settings → Toolchain.",
                rawLog: combinedLog
            )
        }

        let linkStart = Date()
        options.onProgress?(0.75, "Linking \(moduleName)…")
        let linkedOutputURL: URL
        switch settings.targetType {
        case .moduleDylib:
            linkedOutputURL = buildDir.appendingPathComponent("\(moduleName).dylib")
        case .framework:
            linkedOutputURL = buildDir.appendingPathComponent("\(moduleName).framework.dylib")
        case .app, .swiftTests:
            linkedOutputURL = buildDir.appendingPathComponent(moduleName)
        case .python, .webApp:
            return fail("Target '\(settings.targetType.displayName)' runs in the on-device Linux OS runtime rather than the native iOS compiler.")
        }
        try? fm.removeItem(at: linkedOutputURL)

        let linkArgs = buildLinkerArguments(
            moduleName: moduleName,
            objectFileURLs: allObjectURLs,
            outputURL: linkedOutputURL,
            settings: settings,
            linkJobs: effectiveJobs,
            needsCppRuntime: sources.hasCppSources,
            compilerRTPath: compilerRTPath,
            minOS: minOS,
            sdk: sdk
        )

        combinedLog += "\n=== ld64.lld (--threads=\(effectiveJobs)) ===\n"
        let (linkExit, linkOutput) = invokeCapturingStdIO(entry: otcLink, arguments: linkArgs)
        if !linkOutput.isEmpty {
            combinedLog += linkOutput
            if !combinedLog.hasSuffix("\n") { combinedLog += "\n" }
        }
        phaseTimings.append(LCStudioPhaseTiming(id: "link", name: "Link", durationSeconds: Date().timeIntervalSince(linkStart)))

        guard linkExit == 0, fm.fileExists(atPath: linkedOutputURL.path) else {
            return fail("Linking failed with exit code \(linkExit).", rawLog: combinedLog)
        }

        let diagnostics = LCDiagnosticsParser.parse(combinedLog, projectRootPath: projectDir.path)

        // 4. Package output artifact
        let packageStart = Date()
        options.onProgress?(0.90, "Packaging \(settings.targetType.displayName)…")

        switch settings.targetType {
        case .app:
            let appBundleURL = buildDir.appendingPathComponent("\(moduleName).app", isDirectory: true)
            do {
                try LCStudioBundlePackager.assembleAppBundle(
                    executableURL: linkedOutputURL,
                    project: project,
                    projectDir: projectDir,
                    settings: settings,
                    destinationAppURL: appBundleURL
                )
            } catch {
                combinedLog += "\nPackaging error: \(error.localizedDescription)\n"
                return fail("Failed to package .app bundle: \(error.localizedDescription)", rawLog: combinedLog)
            }
            phaseTimings.append(LCStudioPhaseTiming(id: "package", name: "Package .app", durationSeconds: Date().timeIntervalSince(packageStart)))
            return LCStudioBuildResult(
                projectId: project.id,
                succeeded: true,
                durationSeconds: Date().timeIntervalSince(startTime),
                backendUsed: adapterName,
                sdkVersion: sdk.version,
                minimumIOSVersion: minOS,
                diagnostics: diagnostics,
                rawLog: combinedLog,
                outputAppPath: appBundleURL.path,
                phaseTimings: phaseTimings,
                memoryBeforeBytes: memBefore,
                memoryAfterBytes: LCBuilderGlobalPreferences.currentFootprintBytes(),
                cachedObjectCount: cachedObjectCount,
                compiledFileCount: compiledFileCount
            )

        case .framework:
            let frameworkURL = buildDir.appendingPathComponent("\(moduleName).framework", isDirectory: true)
            do {
                try LCStudioArtifactPackager.assembleFrameworkBundle(
                    dylibURL: linkedOutputURL,
                    project: project,
                    projectDir: projectDir,
                    settings: settings,
                    destinationFrameworkURL: frameworkURL,
                    fileManager: fm
                )
            } catch {
                combinedLog += "\nFramework packaging error: \(error.localizedDescription)\n"
                return fail("Failed to package .framework bundle: \(error.localizedDescription)", rawLog: combinedLog)
            }
            phaseTimings.append(LCStudioPhaseTiming(id: "package", name: "Package .framework", durationSeconds: Date().timeIntervalSince(packageStart)))
            return LCStudioBuildResult(
                projectId: project.id,
                succeeded: true,
                durationSeconds: Date().timeIntervalSince(startTime),
                backendUsed: adapterName,
                sdkVersion: sdk.version,
                minimumIOSVersion: minOS,
                diagnostics: diagnostics,
                rawLog: combinedLog,
                phaseTimings: phaseTimings,
                memoryBeforeBytes: memBefore,
                memoryAfterBytes: LCBuilderGlobalPreferences.currentFootprintBytes(),
                cachedObjectCount: cachedObjectCount,
                compiledFileCount: compiledFileCount,
                outputFrameworkPath: frameworkURL.path
            )

        case .moduleDylib:
            return LCStudioBuildResult(
                projectId: project.id,
                succeeded: true,
                durationSeconds: Date().timeIntervalSince(startTime),
                backendUsed: adapterName,
                sdkVersion: sdk.version,
                minimumIOSVersion: minOS,
                diagnostics: diagnostics,
                rawLog: combinedLog,
                outputDylibPath: linkedOutputURL.path,
                phaseTimings: phaseTimings,
                memoryBeforeBytes: memBefore,
                memoryAfterBytes: LCBuilderGlobalPreferences.currentFootprintBytes(),
                cachedObjectCount: cachedObjectCount,
                compiledFileCount: compiledFileCount
            )

        case .swiftTests:
            return LCStudioBuildResult(
                projectId: project.id,
                succeeded: true,
                durationSeconds: Date().timeIntervalSince(startTime),
                backendUsed: adapterName,
                sdkVersion: sdk.version,
                minimumIOSVersion: minOS,
                diagnostics: diagnostics,
                rawLog: combinedLog,
                phaseTimings: phaseTimings,
                memoryBeforeBytes: memBefore,
                memoryAfterBytes: LCBuilderGlobalPreferences.currentFootprintBytes(),
                cachedObjectCount: cachedObjectCount,
                compiledFileCount: compiledFileCount
            )

        case .python, .webApp:
            return fail("Target '\(settings.targetType.displayName)' runs in the on-device Linux OS runtime and does not produce an iOS bundle.", rawLog: combinedLog)
        }
    }

    // MARK: - Live Syntax & Typecheck (Tier 2 IDE Diagnostics)

    /// Serialized, zero-codegen live syntax/typecheck pass using the on-device `LCToolchain.framework`
    /// (`swift-frontend -typecheck -primary-file` for Swift; `clang -fsyntax-only -Wall -Wextra` for C/ObjC/C++).
    /// Writes the unsaved editor buffer into a temporary shadow directory so on-disk files are never mutated.
    static func runLiveSyntaxCheck(
        projectDir: URL,
        activeFilePath: String,
        activeFileContent: String,
        settings: LCStudioBuildSettings,
        sdk: LCInstalledSDK
    ) async -> [LCStudioDiagnostic] {
        guard settings.targetType.requiresIOSSDK else { return [] }

        let normalizedActivePath = activeFilePath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !normalizedActivePath.isEmpty else { return [] }

        let ext = (normalizedActivePath as NSString).pathExtension.lowercased()
        let isSwift = ext == "swift"
        let cExts: Set<String> = ["c", "m", "mm", "cpp", "cc", "cxx"]
        guard isSwift || cExts.contains(ext) else { return [] }

        let availability = LCStudioToolchainAvailability.detect()
        let (customToolchainPath, moduleCacheURL): (String, URL) = await MainActor.run {
            (
                LCBuilderGlobalPreferences.shared.customToolchainURL.trimmingCharacters(in: .whitespacesAndNewlines),
                LCSDKManager.shared.moduleCacheURL(for: sdk.version)
            )
        }

        let resolvedDylibPath: String? = {
            if !customToolchainPath.isEmpty {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: customToolchainPath, isDirectory: &isDir), !isDir.boolValue {
                    return customToolchainPath
                }
            }
            return availability.onDevicePath
        }()

        guard let dylibPath = resolvedDylibPath else { return [] }

        return await withCheckedContinuation { continuation in
            Self.executionQueue.async {
                let diags = Self.executeLiveSyntaxCheckSynchronously(
                    dylibPath: dylibPath,
                    projectDir: projectDir,
                    activeFilePath: normalizedActivePath,
                    activeFileContent: activeFileContent,
                    isSwift: isSwift,
                    ext: ext,
                    settings: settings,
                    sdk: sdk,
                    moduleCacheURL: moduleCacheURL
                )
                continuation.resume(returning: diags)
            }
        }
    }

    private static func executeLiveSyntaxCheckSynchronously(
        dylibPath: String,
        projectDir: URL,
        activeFilePath: String,
        activeFileContent: String,
        isSwift: Bool,
        ext: String,
        settings: LCStudioBuildSettings,
        sdk: LCInstalledSDK,
        moduleCacheURL: URL
    ) -> [LCStudioDiagnostic] {
        let fm = FileManager.default

        let signatureGuard = LCToolchainManager.verifyExternalToolchainReadyForDlopen(binaryPath: dylibPath)
        guard signatureGuard.ok else { return [] }

        let toolchainDir = URL(fileURLWithPath: dylibPath).deletingLastPathComponent()
        let resourceDirPath = LCToolchainManager.resolveResourceDirPath(toolchainDir: toolchainDir)
        let pluginConfig = discoverMacroPluginConfig(toolchainDir: toolchainDir, fileManager: fm)

        if let macroCompatPath = pluginConfig.macroOSCompatPath {
            _ = dlopen(macroCompatPath, RTLD_NOW | RTLD_GLOBAL | RTLD_NODELETE)
        }

        guard let handle = dlopen(dylibPath, RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE) else {
            return []
        }

        let otcLinkCanRunAgain: OTCLinkCanRunAgainFn? = dlsym(handle, "otc_link_can_run_again").map {
            unsafeBitCast($0, to: OTCLinkCanRunAgainFn.self)
        }
        let abiVersion: Int32 = {
            if let abiSym = dlsym(handle, "otc_abi_version") {
                return unsafeBitCast(abiSym, to: OTCABIVersionFn.self)()
            }
            if otcLinkCanRunAgain != nil && dlsym(handle, "otc_clang") == nil {
                return 3
            }
            return 2
        }()

        let shadowDir = fm.temporaryDirectory.appendingPathComponent(
            "lc-livecheck-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? fm.removeItem(at: shadowDir) }

        let shadowFileURL = shadowDir.appendingPathComponent(activeFilePath)
        do {
            try fm.createDirectory(at: shadowFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try activeFileContent.write(to: shadowFileURL, atomically: true, encoding: .utf8)
            try fm.createDirectory(at: moduleCacheURL, withIntermediateDirectories: true)
        } catch {
            return []
        }

        var extraHeaderDirs: [URL] = []
        if settings.targetType == .moduleDylib {
            if let hookIncludeDir = try? LCStudioArtifactPackager.materializeModuleHookHeaders(in: projectDir, fileManager: fm) {
                extraHeaderDirs.append(hookIncludeDir)
            }
        }

        let minOSRaw = settings.minimumIOSVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let minOS = minOSRaw.isEmpty ? "17.0" : minOSRaw
        let bridgingHeaderURL = resolveBridgingHeader(settings.bridgingHeaderPath, in: projectDir, fileManager: fm)

        let rawOutput: String
        if isSwift {
            guard let frontendSym = dlsym(handle, "otc_frontend") else { return [] }
            let otcFrontend: OTCToolInvoker = abiVersion >= 3
                ? .v3(unsafeBitCast(frontendSym, to: OTCToolEntryV3.self), stripLeadingToolName: true)
                : .v2(unsafeBitCast(frontendSym, to: OTCToolEntry.self))

            let sources = collectProjectSources(
                in: projectDir,
                includeTests: settings.targetType == .swiftTests,
                fileManager: fm
            )
            let targetDiskPath = projectDir.appendingPathComponent(activeFilePath).standardizedFileURL.path
            var swiftFiles: [URL] = []
            var replacedActive = false
            for file in sources.swiftFiles {
                if file.standardizedFileURL.path == targetDiskPath {
                    swiftFiles.append(shadowFileURL)
                    replacedActive = true
                } else {
                    swiftFiles.append(file)
                }
            }
            if !replacedActive {
                swiftFiles.append(shadowFileURL)
            }

            let moduleName = LCStudioBundlePackager.makeExecutableName(from: projectDir.lastPathComponent)
            var args: [String] = [
                "swift-frontend",
                "-typecheck",
                "-module-name", moduleName,
                "-target", "arm64-apple-ios\(minOS)",
                "-sdk", sdk.rootPath,
                "-module-cache-path", moduleCacheURL.path,
                "-parse-as-library",
                "-enable-cross-import-overlays",
            ]
            if let resourceDirPath {
                args.append(contentsOf: ["-resource-dir", resourceDirPath])
            }
            let swiftVer = settings.swiftLanguageVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            if !swiftVer.isEmpty {
                args.append(contentsOf: ["-swift-version", swiftVer])
            }
            let strictMode = settings.strictConcurrency.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if strictMode == "minimal" || strictMode == "targeted" || strictMode == "complete" {
                args.append("-strict-concurrency=\(strictMode)")
            }
            for headerDir in extraHeaderDirs {
                args.append(contentsOf: ["-I", headerDir.path])
            }
            if let bridgingHeaderURL {
                args.append(contentsOf: ["-import-objc-header", bridgingHeaderURL.path])
            }
            var conditions = settings.customCompilationConditions
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !conditions.contains("DEBUG") {
                conditions.insert("DEBUG", at: 0)
            }
            for cond in conditions {
                args.append(contentsOf: ["-D", cond])
            }
            if settings.targetType == .swiftTests {
                args.append("-enable-testing")
            }
            if let serverPath = pluginConfig.inProcessServerPath,
               let pluginsDirPath = pluginConfig.pluginsDirectoryPath {
                args.append(contentsOf: ["-in-process-plugin-server-path", serverPath])
                args.append(contentsOf: ["-plugin-path", pluginsDirPath])
            } else {
                for pluginPath in pluginConfig.standalonePluginPaths {
                    args.append(contentsOf: ["-load-plugin-library", pluginPath])
                }
            }
            for rawFlag in settings.swiftFlags {
                args.append(contentsOf: tokenizeShellFlags(rawFlag))
            }
            for file in swiftFiles {
                if file.standardizedFileURL.path == shadowFileURL.standardizedFileURL.path {
                    args.append(contentsOf: ["-primary-file", file.path])
                } else {
                    args.append(file.path)
                }
            }

            let (_, output) = invokeCapturingStdIO(entry: otcFrontend, arguments: args)
            rawOutput = output
        } else {
            guard let clangSym = dlsym(handle, "otc_clang") else { return [] }
            let otcClang: OTCToolInvoker = abiVersion >= 3
                ? .v3(unsafeBitCast(clangSym, to: OTCToolEntryV3.self), stripLeadingToolName: false)
                : .v2(unsafeBitCast(clangSym, to: OTCToolEntry.self))

            let lang: String
            let isObjC: Bool
            let isCpp: Bool
            switch ext {
            case "m": lang = "objective-c"; isObjC = true; isCpp = false
            case "mm": lang = "objective-c++"; isObjC = true; isCpp = true
            case "cpp", "cc", "cxx": lang = "c++"; isObjC = false; isCpp = true
            default: lang = "c"; isObjC = false; isCpp = false
            }

            let activeParentDir = projectDir.appendingPathComponent(activeFilePath).deletingLastPathComponent()
            var args: [String] = [
                isCpp ? "clang++" : "clang",
                "-x", lang,
                "-fsyntax-only",
                "-Wall",
                "-Wextra",
                "-target", "arm64-apple-ios\(minOS)",
                "-isysroot", sdk.rootPath,
                "-I", projectDir.path,
                "-I", projectDir.appendingPathComponent("Sources", isDirectory: true).path,
                "-I", projectDir.appendingPathComponent("Headers", isDirectory: true).path,
                "-I", activeParentDir.path,
            ]
            if let resourceDirPath {
                let clangResourceDir = URL(fileURLWithPath: resourceDirPath)
                    .appendingPathComponent("clang", isDirectory: true).path
                args.append(contentsOf: ["-resource-dir", clangResourceDir])
            }
            for headerDir in extraHeaderDirs {
                args.append(contentsOf: ["-I", headerDir.path])
            }
            if isObjC {
                args.append(contentsOf: ["-fobjc-arc", "-Warc-retain-cycles"])
            }
            if isCpp {
                args.append("-std=c++20")
            }
            var conditions = settings.customCompilationConditions
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !conditions.contains("DEBUG") {
                conditions.insert("DEBUG", at: 0)
            }
            for cond in conditions {
                args.append("-D\(cond)")
            }
            for rawFlag in settings.cFlags {
                args.append(contentsOf: tokenizeShellFlags(rawFlag))
            }
            args.append(shadowFileURL.path)

            let (_, output) = invokeCapturingStdIO(entry: otcClang, arguments: args)
            rawOutput = output
        }

        guard !rawOutput.isEmpty else { return [] }

        let shadowPath = shadowFileURL.standardizedFileURL.path
        let shadowRoot = shadowDir.standardizedFileURL.path
        let projectRoot = projectDir.standardizedFileURL.path
        let normalizedLog = rawOutput
            .replacingOccurrences(of: shadowPath, with: activeFilePath)
            .replacingOccurrences(of: shadowRoot + "/", with: "")
            .replacingOccurrences(of: "/private" + shadowRoot + "/", with: "")
            .replacingOccurrences(of: projectRoot + "/", with: "")
            .replacingOccurrences(of: "/private" + projectRoot + "/", with: "")

        let parsed = LCDiagnosticsParser.parse(normalizedLog, projectRootPath: projectRoot)
        return parsed.compactMap { diag -> LCStudioDiagnostic? in
            let diagPath = diag.filePath?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            // Keep diagnostics targeting the active file (or fileless syntax errors from this pass).
            if let diagPath, !diagPath.isEmpty,
               diagPath != activeFilePath,
               !diagPath.hasSuffix("/\(activeFilePath)"),
               !activeFilePath.hasSuffix("/\(diagPath)") {
                return nil
            }
            return LCStudioDiagnostic(
                filePath: activeFilePath,
                line: diag.line,
                column: diag.column,
                severity: diag.severity,
                message: diag.message,
                source: .liveTypecheck,
                ruleId: diag.ruleId,
                endLine: diag.endLine,
                endColumn: diag.endColumn,
                quickFixTitle: diag.quickFixTitle,
                quickFixReplacement: diag.quickFixReplacement
            )
        }
    }

    private static func buildClangArguments(
        sourceFile: URL,
        objectFileURL: URL,
        projectDir: URL,
        extraHeaderDirs: [URL],
        resourceDirPath: String?,
        settings: LCStudioBuildSettings,
        optLevel: LCStudioOptimizationLevel,
        lowMemoryMode: Bool,
        minOS: String,
        sdk: LCInstalledSDK
    ) -> [String] {
        let ext = sourceFile.pathExtension.lowercased()
        let lang: String
        let isObjC: Bool
        let isCpp: Bool
        switch ext {
        case "m":
            lang = "objective-c"; isObjC = true; isCpp = false
        case "mm":
            lang = "objective-c++"; isObjC = true; isCpp = true
        case "cpp", "cc", "cxx":
            lang = "c++"; isObjC = false; isCpp = true
        default:
            lang = "c"; isObjC = false; isCpp = false
        }

        var args: [String] = [
            isCpp ? "clang++" : "clang",
            "-x", lang,
            "-c",
            "-Wall",
            "-Wextra",
            "-target", "arm64-apple-ios\(minOS)",
            "-isysroot", sdk.rootPath,
            optLevel.clangFlag,
            "-I", projectDir.path,
            "-I", projectDir.appendingPathComponent("Sources", isDirectory: true).path,
            "-I", projectDir.appendingPathComponent("Headers", isDirectory: true).path,
        ]
        if let resourceDirPath {
            let clangResourceDir = URL(fileURLWithPath: resourceDirPath)
                .appendingPathComponent("clang", isDirectory: true).path
            args.append(contentsOf: ["-resource-dir", clangResourceDir])
        }
        for headerDir in extraHeaderDirs {
            args.append(contentsOf: ["-I", headerDir.path])
        }
        if isObjC {
            args.append(contentsOf: ["-fobjc-arc", "-Warc-retain-cycles"])
        }
        if isCpp {
            args.append("-std=c++20")
        }
        if !optLevel.isOptimized && !lowMemoryMode {
            args.append("-g")
        }
        var conditions = settings.customCompilationConditions
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !optLevel.isOptimized && !conditions.contains("DEBUG") {
            conditions.insert("DEBUG", at: 0)
        }
        for cond in conditions {
            args.append("-D\(cond)")
        }
        for rawFlag in settings.cFlags {
            args.append(contentsOf: tokenizeShellFlags(rawFlag))
        }
        args.append(contentsOf: [sourceFile.path, "-o", objectFileURL.path])
        return args
    }

    private static func buildFrontendArguments(
        moduleName: String,
        swiftFiles: [URL],
        primaryFile: URL?,
        objectFileURL: URL,
        settings: LCStudioBuildSettings,
        optLevel: LCStudioOptimizationLevel,
        lowMemoryMode: Bool,
        compileJobs: Int,
        minOS: String,
        sdk: LCInstalledSDK,
        moduleCacheURL: URL,
        extraHeaderDirs: [URL],
        bridgingHeaderURL: URL?,
        resourceDirPath: String?,
        pluginConfig: MacroPluginConfig
    ) -> [String] {
        var args: [String] = [
            "swift-frontend",
            "-c",
            "-module-name", moduleName,
            "-target", "arm64-apple-ios\(minOS)",
            "-sdk", sdk.rootPath,
            "-module-cache-path", moduleCacheURL.path,
            "-num-threads", String(max(1, compileJobs)),
            "-parse-as-library",
            "-enable-cross-import-overlays",
        ]

        if let resourceDirPath {
            args.append(contentsOf: ["-resource-dir", resourceDirPath])
        }

        let swiftVer = settings.swiftLanguageVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if !swiftVer.isEmpty {
            args.append(contentsOf: ["-swift-version", swiftVer])
        }

        let strictMode = settings.strictConcurrency.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if strictMode == "minimal" || strictMode == "targeted" || strictMode == "complete" {
            args.append("-strict-concurrency=\(strictMode)")
        }

        args.append(optLevel.swiftFlag)
        if !optLevel.isOptimized && !lowMemoryMode {
            args.append("-g")
        }

        if primaryFile == nil && swiftFiles.count > 1 && !lowMemoryMode {
            args.append("-whole-module-optimization")
        }

        for headerDir in extraHeaderDirs {
            args.append(contentsOf: ["-I", headerDir.path])
        }
        if let bridgingHeaderURL {
            args.append(contentsOf: ["-import-objc-header", bridgingHeaderURL.path])
        }

        var conditions = settings.customCompilationConditions
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !optLevel.isOptimized && !conditions.contains("DEBUG") {
            conditions.insert("DEBUG", at: 0)
        }
        for condition in conditions {
            args.append(contentsOf: ["-D", condition])
        }

        if settings.targetType == .swiftTests {
            args.append("-enable-testing")
        }

        if let serverPath = pluginConfig.inProcessServerPath,
           let pluginsDirPath = pluginConfig.pluginsDirectoryPath {
            args.append(contentsOf: ["-in-process-plugin-server-path", serverPath])
            args.append(contentsOf: ["-plugin-path", pluginsDirPath])
        } else {
            for pluginPath in pluginConfig.standalonePluginPaths {
                args.append(contentsOf: ["-load-plugin-library", pluginPath])
            }
        }

        for rawFlag in settings.swiftFlags {
            args.append(contentsOf: tokenizeShellFlags(rawFlag))
        }

        for file in swiftFiles {
            if let primaryFile, file.standardizedFileURL.path == primaryFile.standardizedFileURL.path {
                args.append(contentsOf: ["-primary-file", file.path])
            } else {
                args.append(file.path)
            }
        }

        args.append(contentsOf: ["-o", objectFileURL.path])
        return args
    }

    private static func buildLinkerArguments(
        moduleName: String,
        objectFileURLs: [URL],
        outputURL: URL,
        settings: LCStudioBuildSettings,
        linkJobs: Int,
        needsCppRuntime: Bool,
        compilerRTPath: String?,
        minOS: String,
        sdk: LCInstalledSDK
    ) -> [String] {
        var args: [String] = [
            "ld64.lld",
            "-arch", "arm64",
            "--threads=\(max(1, linkJobs))",
            "-platform_version", "ios", minOS, sdk.version,
            "-syslibroot", sdk.rootPath,
            "-L", "\(sdk.rootPath)/usr/lib",
            "-L", "\(sdk.rootPath)/usr/lib/swift",
            "-F", "\(sdk.rootPath)/System/Library/Frameworks",
            "-headerpad_max_install_names",
            "-fixup_chains",
            "-adhoc_codesign",
            "-ObjC",
        ]

        switch settings.targetType {
        case .moduleDylib:
            args.append("-dylib")
            args.append(contentsOf: ["-install_name", "@rpath/\(moduleName).dylib"])
            args.append(contentsOf: ["-rpath", "@loader_path"])
            args.append(contentsOf: ["-rpath", "@executable_path/Frameworks"])
        case .framework:
            args.append("-dylib")
            args.append(contentsOf: ["-install_name", "@rpath/\(moduleName).framework/\(moduleName)"])
            args.append(contentsOf: ["-rpath", "@loader_path/Frameworks"])
            args.append(contentsOf: ["-rpath", "@executable_path/Frameworks"])
        case .app, .swiftTests, .python, .webApp:
            args.append(contentsOf: ["-rpath", "@executable_path/Frameworks"])
            args.append(contentsOf: ["-rpath", "/usr/lib/swift"])
        }

        for objURL in objectFileURLs {
            args.append(objURL.path)
        }

        args.append(contentsOf: [
            "-lSystem",
            "-lobjc",
        ])
        if needsCppRuntime {
            args.append("-lc++")
        }
        if let compilerRTPath, !compilerRTPath.isEmpty {
            args.append(compilerRTPath)
        }

        var linked = Set<String>(["Foundation", "UIKit", "SwiftUI"])
        args.append(contentsOf: [
            "-framework", "Foundation",
            "-framework", "UIKit",
            "-framework", "SwiftUI",
        ])
        for rawFramework in settings.linkedFrameworks {
            var fw = rawFramework.trimmingCharacters(in: .whitespacesAndNewlines)
            if fw.hasSuffix(".framework") {
                fw = String(fw.dropLast(".framework".count))
            }
            if !fw.isEmpty && linked.insert(fw).inserted {
                args.append(contentsOf: ["-framework", fw])
            }
        }

        for flag in settings.extraLinkerFlags {
            args.append(contentsOf: tokenizeShellFlags(flag))
        }

        args.append(contentsOf: ["-o", outputURL.path])
        return args
    }

    static func tokenizeShellFlags(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var activeQuote: Character? = nil
        var escaped = false

        for ch in raw {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && activeQuote != "'" {
                escaped = true
                continue
            }
            if let q = activeQuote {
                if ch == q {
                    activeQuote = nil
                } else {
                    current.append(ch)
                }
                continue
            }
            if ch == "\"" || ch == "'" {
                activeQuote = ch
                continue
            }
            if ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func resolveBridgingHeader(
        _ rawPath: String?,
        in projectDir: URL,
        fileManager fm: FileManager
    ) -> URL? {
        guard let rawPath else { return nil }
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
        let canonicalRoot = projectDir.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        let candidate = projectDir.appendingPathComponent(trimmed).resolvingSymlinksInPath().standardizedFileURL
        guard candidate.path.hasPrefix(rootPrefix) else { return nil }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
        return candidate
    }

    private static func discoverMacroPluginConfig(toolchainDir: URL, fileManager fm: FileManager) -> MacroPluginConfig {
        let pluginsDir = toolchainDir.appendingPathComponent("Plugins", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(
            at: pluginsDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return MacroPluginConfig(
                inProcessServerPath: nil,
                pluginsDirectoryPath: nil,
                standalonePluginPaths: [],
                macroOSCompatPath: nil
            )
        }

        let dylibs = entries
            .filter { url in
                let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                return vals?.isRegularFile == true && vals?.isSymbolicLink != true && url.pathExtension.lowercased() == "dylib"
            }
            .sorted { $0.path < $1.path }

        let serverURL = dylibs.first { $0.lastPathComponent == "libSwiftInProcPluginServer.dylib" }
        let compatURL = dylibs.first { $0.lastPathComponent == "libMacroOSCompat.dylib" }
        let standalone = dylibs
            .filter {
                let name = $0.lastPathComponent
                return name != "libSwiftInProcPluginServer.dylib" && name != "libMacroOSCompat.dylib"
            }
            .map(\.path)

        return MacroPluginConfig(
            inProcessServerPath: serverURL?.path,
            pluginsDirectoryPath: dylibs.isEmpty ? nil : pluginsDir.path,
            standalonePluginPaths: standalone,
            macroOSCompatPath: compatURL?.path
        )
    }

    private static func collectProjectSources(
        in projectDir: URL,
        includeTests: Bool,
        fileManager fm: FileManager
    ) -> CollectedSources {
        let canonicalRoot = projectDir.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        let cExts: Set<String> = ["c", "m", "mm", "cpp", "cc", "cxx"]

        guard let enumerator = fm.enumerator(
            at: projectDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsPackageDescendants]
        ) else {
            return CollectedSources(swiftFiles: [], cFamilyFiles: [])
        }

        var swiftFiles: [URL] = []
        var cFamilyFiles: [URL] = []
        for case let itemURL as URL in enumerator {
            let name = itemURL.lastPathComponent
            let vals = try? itemURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            if vals?.isSymbolicLink == true {
                if vals?.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            if vals?.isDirectory == true {
                if name == ".build" || name == "agent" || name == ".git" || name == "Resources" || (!includeTests && name == "Tests") {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard vals?.isRegularFile == true else { continue }
            let resolved = itemURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolved.hasPrefix(rootPrefix) else { continue }
            let ext = itemURL.pathExtension.lowercased()
            if ext == "swift" {
                swiftFiles.append(itemURL)
            } else if cExts.contains(ext) {
                cFamilyFiles.append(itemURL)
            }
        }
        return CollectedSources(
            swiftFiles: swiftFiles.sorted { $0.path < $1.path },
            cFamilyFiles: cFamilyFiles.sorted { $0.path < $1.path }
        )
    }

    private static func invokeCapturingStdIO(
        entry: OTCToolInvoker,
        arguments: [String]
    ) -> (exitCode: Int32, output: String) {
        switch entry {
        case .v3(let fn3, let stripLeadingToolName):
            var effectiveArgs = arguments
            if stripLeadingToolName, let first = effectiveArgs.first,
               first == "swift-frontend" || first == "ld64.lld" {
                effectiveArgs.removeFirst()
            }
            let logURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("lc-otc-\(UUID().uuidString).log")
            defer { try? FileManager.default.removeItem(at: logURL) }
            let code = runOnLargeStack { callCEntryV3(fn3, arguments: effectiveArgs, logPath: logURL.path) }
            let output = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            return (code, output)

        case .v2(let fn2):
            return invokeV2CapturingStdIO(entry: fn2, arguments: arguments)
        }
    }

    private static func invokeV2CapturingStdIO(
        entry: OTCToolEntry,
        arguments: [String]
    ) -> (exitCode: Int32, output: String) {
        var pipeFDs: [Int32] = [0, 0]
        guard pipe(&pipeFDs) == 0 else {
            let code = runOnLargeStack { callCEntry(entry, arguments: arguments) }
            return (code, "")
        }

        let readFD = pipeFDs[0]
        let writeFD = pipeFDs[1]

        let savedOut = dup(STDOUT_FILENO)
        let savedErr = dup(STDERR_FILENO)
        guard savedOut >= 0, savedErr >= 0 else {
            if savedOut >= 0 { close(savedOut) }
            if savedErr >= 0 { close(savedErr) }
            close(readFD)
            close(writeFD)
            let code = runOnLargeStack { callCEntry(entry, arguments: arguments) }
            return (code, "")
        }

        let outputBuffer = OSAllocatedUnfairLock(initialState: Data())
        let doneSemaphore = DispatchSemaphore(value: 0)

        DispatchQueue.global(qos: .utility).async {
            var chunk = [UInt8](repeating: 0, count: 8192)
            while true {
                let bytesRead = read(readFD, &chunk, chunk.count)
                if bytesRead > 0 {
                    let bytes = Data(chunk[0..<bytesRead])
                    outputBuffer.withLock { data in
                        if data.count < 4 * 1024 * 1024 {
                            data.append(bytes)
                        }
                    }
                } else if bytesRead == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            close(readFD)
            doneSemaphore.signal()
        }

        fflush(stdout)
        fflush(stderr)
        dup2(writeFD, STDOUT_FILENO)
        dup2(writeFD, STDERR_FILENO)
        close(writeFD)

        let exitCode = runOnLargeStack { callCEntry(entry, arguments: arguments) }

        fflush(stdout)
        fflush(stderr)
        dup2(savedOut, STDOUT_FILENO)
        dup2(savedErr, STDERR_FILENO)
        close(savedOut)
        close(savedErr)

        _ = doneSemaphore.wait(timeout: .now() + .seconds(5))
        let capturedData = outputBuffer.withLock { $0 }
        let text = String(decoding: capturedData, as: UTF8.self)
        return (exitCode, text)
    }

    private final class LargeStackInt32Box: @unchecked Sendable {
        let work: () -> Int32
        var result: Int32 = -1

        init(_ work: @escaping () -> Int32) {
            self.work = work
        }
    }

    /// Runs LLVM/Swift/LLD entry points on a dedicated POSIX thread with a 32 MiB
    /// stack so deep recursive AST/SIL/CodeGen passes never overflow GCD's 512 KiB stack.
    private static func runOnLargeStack(
        bytes: Int = 32 * 1024 * 1024,
        _ work: @escaping () -> Int32
    ) -> Int32 {
        let box = LargeStackInt32Box(work)
        var attr = pthread_attr_t()
        guard pthread_attr_init(&attr) == 0 else {
            return work()
        }
        defer { pthread_attr_destroy(&attr) }

        let alignedSize = max(bytes, Int(PTHREAD_STACK_MIN))
        guard pthread_attr_setstacksize(&attr, alignedSize) == 0 else {
            return work()
        }

        let rawContext = Unmanaged.passRetained(box).toOpaque()
        var threadID: pthread_t?
        let createResult = pthread_create(&threadID, &attr, { ptr in
            let workBox = Unmanaged<LargeStackInt32Box>.fromOpaque(ptr).takeRetainedValue()
            workBox.result = workBox.work()
            return nil
        }, rawContext)

        guard createResult == 0, let tid = threadID else {
            Unmanaged<LargeStackInt32Box>.fromOpaque(rawContext).release()
            return work()
        }

        pthread_join(tid, nil)
        return box.result
    }

    private static func callCEntry(_ entry: OTCToolEntry, arguments: [String]) -> Int32 {
        let dupStrings: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        defer {
            for ptr in dupStrings {
                if let ptr { free(ptr) }
            }
        }
        var constPointers: [UnsafePointer<CChar>?] = dupStrings.map { ptr in
            ptr.map { UnsafePointer($0) }
        }
        constPointers.append(nil)

        return constPointers.withUnsafeBufferPointer { buffer in
            entry(Int32(arguments.count), buffer.baseAddress)
        }
    }

    private static func callCEntryV3(_ entry: OTCToolEntryV3, arguments: [String], logPath: String) -> Int32 {
        let dupStrings: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        defer {
            for ptr in dupStrings {
                if let ptr { free(ptr) }
            }
        }
        var constPointers: [UnsafePointer<CChar>?] = dupStrings.map { ptr in
            ptr.map { UnsafePointer($0) }
        }
        constPointers.append(nil)

        return logPath.withCString { cLogPath in
            constPointers.withUnsafeBufferPointer { buffer in
                entry(Int32(arguments.count), buffer.baseAddress, cLogPath)
            }
        }
    }
}

// MARK: - Remote Mac Xcode Builder Adapter

struct LCRemoteBuilderAdapter: LCStudioCompilerAdapter {
    let name = "Remote Mac Xcode Builder"

    private struct RemoteFileEntry: Codable, Sendable {
        let relativePath: String
        let base64Content: String
    }

    private struct RemoteBuildRequest: Codable, Sendable {
        let project: LCStudioProjectInfo
        let settings: LCStudioBuildSettings
        let files: [RemoteFileEntry]
    }

    private struct RemoteBuildResponse: Codable, Sendable {
        let succeeded: Bool
        let rawLog: String?
        let diagnostics: [LCStudioDiagnostic]?
        let appZipBase64: String?
        let dylibBase64: String?
        let frameworkZipBase64: String?
        let ipaBase64: String?
        let backendUsed: String?
        let sdkVersion: String?
        let minimumIOSVersion: String?
        let error: String?
    }

    private static let maxUploadedFileBytes: Int64 = 32 * 1024 * 1024

    private static let builderSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        configuration.httpAdditionalHeaders = [
            "User-Agent": "LiveContainerStudio/1.0 (iOS; LiveContainer)"
        ]
        return URLSession(configuration: configuration)
    }()

    static func resolveEndpointURL(from baseURL: URL, targetPath: String) -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return baseURL
        }

        var path = components.path
        while path.contains("//") {
            path = path.replacingOccurrences(of: "//", with: "/")
        }
        while path.hasSuffix("/") {
            path.removeLast()
        }

        let suffixesToStrip = ["/api/build", "/api", "/health"]
        var stripped = true
        while stripped {
            stripped = false
            let lower = path.lowercased()
            for suffix in suffixesToStrip {
                if lower.hasSuffix(suffix) {
                    path = String(path.dropLast(suffix.count))
                    while path.hasSuffix("/") {
                        path.removeLast()
                    }
                    stripped = true
                    break
                }
            }
        }

        let cleanTarget = targetPath.hasPrefix("/") ? targetPath : "/\(targetPath)"
        components.path = path + cleanTarget
        return components.url ?? baseURL
    }

    static func applyAuthHeaders(
        to request: inout URLRequest,
        settings: LCStudioBuildSettings,
        token: String?
    ) {
        let cleanedToken = token.map { LCAgentKeychain.sanitizeSecret($0) } ?? ""
        switch settings.remoteBuilderAuthMode {
        case .none:
            break
        case .bearer, .oauthPKCE, .awsSigV4:
            if !cleanedToken.isEmpty {
                request.setValue("Bearer \(cleanedToken)", forHTTPHeaderField: "Authorization")
            }
        case .xAPIKey:
            if !cleanedToken.isEmpty {
                request.setValue(cleanedToken, forHTTPHeaderField: "x-api-key")
            }
        case .customHeader:
            if !cleanedToken.isEmpty {
                let headerName = LCAgentKeychain.sanitizeHeaderName(
                    settings.remoteBuilderAuthHeaderName,
                    fallback: "X-API-Key"
                )
                request.setValue(cleanedToken, forHTTPHeaderField: headerName)
            }
        }
    }

    static func testConnection(
        settings: LCStudioBuildSettings,
        projectId: String,
        tokenOverride: String? = nil
    ) async throws -> LCRemoteBuilderTestResult {
        let startTime = Date()
        let rawEndpoint = settings.remoteBuilderURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawEndpoint.isEmpty else {
            throw LCStudioBuildError.remoteBuilderNotConfigured
        }

        let validatedBaseURL = try LCAgentEndpointValidator.validate(rawEndpoint)
        let healthURL = Self.resolveEndpointURL(from: validatedBaseURL, targetPath: "/health")

        let resolvedToken: String?
        if let tokenOverride {
            resolvedToken = tokenOverride
        } else if let keychainToken = LCAgentKeychain.loadRemoteBuilderToken(for: projectId) {
            resolvedToken = keychainToken
        } else {
            resolvedToken = settings.remoteBuilderToken
        }

        var request = URLRequest(url: healthURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        Self.applyAuthHeaders(to: &request, settings: settings, token: resolvedToken)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.builderSession.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            let scrubbed = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
            throw LCStudioBuildError.remoteBuilderFailed("Could not reach \(healthURL.host ?? rawEndpoint): \(scrubbed)")
        }

        let latencyMs = max(0, Int(Date().timeIntervalSince(startTime) * 1000))
        guard let httpResponse = response as? HTTPURLResponse else {
            throw LCStudioBuildError.remoteBuilderFailed("Server returned a non-HTTP response.")
        }

        let jsonObject = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

        if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
            let serverError = (jsonObject?["error"] as? String)
                ?? (jsonObject?["message"] as? String)
                ?? String(decoding: data.prefix(512), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let scrubbed = LCAgentKeychain.scrubSecrets(from: serverError)
            let detail = scrubbed.isEmpty ? "" : " Server said: \(scrubbed)"
            throw LCStudioBuildError.remoteBuilderFailed(
                "Authentication rejected (HTTP \(httpResponse.statusCode)). Verify your Remote Builder token and Authentication Mode (\(settings.remoteBuilderAuthMode.displayName)).\(detail)"
            )
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let snippet = LCAgentKeychain.scrubSecrets(
                from: String(decoding: data.prefix(1024), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            )
            throw LCStudioBuildError.remoteBuilderFailed("Health check failed with HTTP \(httpResponse.statusCode): \(snippet)")
        }

        let ok = (jsonObject?["ok"] as? Bool) ?? true
        let xcodeVersion = ((jsonObject?["xcode"] as? String)
            ?? (jsonObject?["xcodeVersion"] as? String)
            ?? (jsonObject?["xcode_version"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedXcode = (xcodeVersion?.isEmpty == false) ? xcodeVersion : nil

        let rawSDKs = (jsonObject?["sdks"] as? [String])
            ?? (jsonObject?["availableSDKs"] as? [String])
            ?? (jsonObject?["available_sdks"] as? [String])
            ?? []
        let availableSDKs = rawSDKs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let message: String
        if ok {
            var details: [String] = []
            if let normalizedXcode {
                details.append(normalizedXcode)
            }
            if !availableSDKs.isEmpty {
                details.append("SDKs: \(availableSDKs.joined(separator: ", "))")
            }
            if details.isEmpty {
                message = "Connected to Remote Mac Builder (\(latencyMs) ms)."
            } else {
                message = "Connected to Remote Mac Builder (\(details.joined(separator: " • ")))."
            }
        } else {
            let errText = (jsonObject?["error"] as? String)
                ?? (jsonObject?["message"] as? String)
                ?? "Remote builder reported not ready."
            message = LCAgentKeychain.scrubSecrets(from: errText)
        }

        return LCRemoteBuilderTestResult(
            ok: ok,
            message: message,
            xcodeVersion: normalizedXcode,
            availableSDKs: availableSDKs,
            latencyMs: latencyMs
        )
    }

    func compile(
        project: LCStudioProjectInfo,
        projectDir: URL,
        settings: LCStudioBuildSettings,
        sdk: LCInstalledSDK?,
        options: LCStudioCompileOptions = LCStudioCompileOptions()
    ) async throws -> LCStudioBuildResult {
        let startTime = Date()
        let memBefore = LCBuilderGlobalPreferences.currentFootprintBytes()
        var phaseTimings: [LCStudioPhaseTiming] = []
        let rawEndpoint = (options.customRemoteURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? options.customRemoteURL!.trimmingCharacters(in: .whitespacesAndNewlines)
            : settings.remoteBuilderURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawEndpoint.isEmpty else {
            throw LCStudioBuildError.remoteBuilderNotConfigured
        }

        // Validate endpoint with LCAgentEndpointValidator so LAN/Tailscale http:// and public https:// work cleanly.
        let validatedBaseURL = try LCAgentEndpointValidator.validate(rawEndpoint)
        let buildEndpointURL = Self.resolveEndpointURL(from: validatedBaseURL, targetPath: "/api/build")

        let resolvedToken = LCAgentKeychain.loadRemoteBuilderToken(for: project.id)
            ?? settings.remoteBuilderToken

        var mutableSanitizedSettings = settings
        mutableSanitizedSettings.remoteBuilderToken = ""
        let sanitizedSettings = mutableSanitizedSettings

        options.onProgress?(0.10, "Uploading sources to remote builder…")
        let uploadStart = Date()
        let payloadData: Data = try await lcRunOffMain {
            let files = try Self.collectUploadFiles(in: projectDir)
            let requestBody = RemoteBuildRequest(project: project, settings: sanitizedSettings, files: files)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            return try encoder.encode(requestBody)
        }

        var urlRequest = URLRequest(url: buildEndpointURL)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 300
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        Self.applyAuthHeaders(to: &urlRequest, settings: sanitizedSettings, token: resolvedToken)
        urlRequest.httpBody = payloadData

        options.onProgress?(0.35, "Building on remote Mac Xcode builder…")
        let responseData: Data
        let response: URLResponse
        do {
            (responseData, response) = try await Self.builderSession.data(for: urlRequest)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            let scrubbed = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
            throw LCStudioBuildError.remoteBuilderFailed("Could not reach \(buildEndpointURL.host ?? rawEndpoint): \(scrubbed)")
        }
        phaseTimings.append(LCStudioPhaseTiming(id: "remote_compile", name: "Remote Compile", durationSeconds: Date().timeIntervalSince(uploadStart)))
        guard let httpResponse = response as? HTTPURLResponse else {
            throw LCStudioBuildError.remoteBuilderFailed("Server returned a non-HTTP response.")
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if !(200...299).contains(httpResponse.statusCode) {
            if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                let decodedErr = try? decoder.decode(RemoteBuildResponse.self, from: responseData)
                let serverMsg = decodedErr?.error ?? decodedErr?.rawLog ?? String(decoding: responseData.prefix(512), as: UTF8.self)
                let scrubbed = LCAgentKeychain.scrubSecrets(from: serverMsg.trimmingCharacters(in: .whitespacesAndNewlines))
                let authHint = "Remote Builder authentication failed (HTTP \(httpResponse.statusCode)). Verify your token and Authentication Mode (\(sanitizedSettings.remoteBuilderAuthMode.displayName))."
                let combined = scrubbed.isEmpty ? authHint : "\(authHint) \(scrubbed)"
                throw LCStudioBuildError.remoteBuilderFailed(combined)
            }
            if let decodedErr = try? decoder.decode(RemoteBuildResponse.self, from: responseData) {
                let rawLog = decodedErr.rawLog ?? decodedErr.error ?? "HTTP \(httpResponse.statusCode)"
                let diagnostics = (decodedErr.diagnostics?.isEmpty == false)
                    ? decodedErr.diagnostics!
                    : LCDiagnosticsParser.parse(rawLog, projectRootPath: projectDir.path)
                return LCStudioBuildResult(
                    projectId: project.id,
                    succeeded: false,
                    durationSeconds: Date().timeIntervalSince(startTime),
                    backendUsed: decodedErr.backendUsed ?? name,
                    sdkVersion: decodedErr.sdkVersion ?? sdk?.version ?? settings.sdkVersion,
                    minimumIOSVersion: decodedErr.minimumIOSVersion ?? settings.minimumIOSVersion,
                    diagnostics: diagnostics.isEmpty
                        ? [LCStudioDiagnostic(severity: .error, message: rawLog)]
                        : diagnostics,
                    rawLog: rawLog
                )
            }
            let snippet = LCAgentKeychain.scrubSecrets(from: String(decoding: responseData.prefix(2048), as: UTF8.self))
            throw LCStudioBuildError.remoteBuilderFailed("HTTP \(httpResponse.statusCode): \(snippet)")
        }

        let remoteResult: RemoteBuildResponse
        do {
            remoteResult = try decoder.decode(RemoteBuildResponse.self, from: responseData)
        } catch {
            let snippet = LCAgentKeychain.scrubSecrets(from: String(decoding: responseData.prefix(1024), as: UTF8.self))
            throw LCStudioBuildError.remoteBuilderFailed("Invalid JSON response from builder (\(error.localizedDescription)): \(snippet)")
        }

        let rawLog = remoteResult.rawLog ?? remoteResult.error ?? ""
        let parsedDiagnostics: [LCStudioDiagnostic]
        if let serverDiags = remoteResult.diagnostics, !serverDiags.isEmpty {
            parsedDiagnostics = serverDiags
        } else {
            parsedDiagnostics = LCDiagnosticsParser.parse(rawLog, projectRootPath: projectDir.path)
        }

        options.onProgress?(0.85, "Unpacking remote build artifacts…")
        let unpackStart = Date()
        let unpacked = try await lcRunOffMain {
            try Self.unpackRemoteArtifacts(
                response: remoteResult,
                project: project,
                projectDir: projectDir
            )
        }
        phaseTimings.append(LCStudioPhaseTiming(id: "unpack", name: "Unpack Artifacts", durationSeconds: Date().timeIntervalSince(unpackStart)))

        let finalBackend = remoteResult.backendUsed?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? remoteResult.backendUsed!
            : name

        return LCStudioBuildResult(
            projectId: project.id,
            succeeded: remoteResult.succeeded,
            durationSeconds: Date().timeIntervalSince(startTime),
            backendUsed: finalBackend,
            sdkVersion: remoteResult.sdkVersion ?? sdk?.version ?? settings.sdkVersion,
            minimumIOSVersion: remoteResult.minimumIOSVersion ?? settings.minimumIOSVersion,
            diagnostics: parsedDiagnostics,
            rawLog: rawLog,
            outputAppPath: unpacked.appPath,
            outputDylibPath: unpacked.dylibPath,
            outputIPAPath: unpacked.ipaPath,
            phaseTimings: phaseTimings,
            memoryBeforeBytes: memBefore,
            memoryAfterBytes: LCBuilderGlobalPreferences.currentFootprintBytes(),
            outputFrameworkPath: unpacked.frameworkPath
        )
    }

    private static func collectUploadFiles(in projectDir: URL) throws -> [RemoteFileEntry] {
        let fm = FileManager.default
        let canonicalRoot = projectDir.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

        guard let enumerator = fm.enumerator(
            at: projectDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) else {
            return []
        }

        var entries: [RemoteFileEntry] = []
        for case let fileURL as URL in enumerator {
            let name = fileURL.lastPathComponent
            let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
            if vals?.isSymbolicLink == true {
                if vals?.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            if vals?.isDirectory == true {
                if name == ".build" || name == "agent" || name == ".git" || name == "__MACOSX" {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard vals?.isRegularFile == true, name != ".DS_Store", name != "build-settings.json" else { continue }
            let size = Int64(vals?.fileSize ?? 0)
            guard size <= maxUploadedFileBytes else { continue }

            let resolved = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolved.hasPrefix(rootPrefix) else { continue }
            let relPath = String(resolved.dropFirst(rootPrefix.count))
            guard !relPath.isEmpty else { continue }

            let data = try Data(contentsOf: fileURL)
            entries.append(RemoteFileEntry(
                relativePath: relPath,
                base64Content: data.base64EncodedString()
            ))
        }

        return entries.sorted { $0.relativePath < $1.relativePath }
    }

    private struct UnpackedArtifacts: Sendable {
        let appPath: String?
        let dylibPath: String?
        let frameworkPath: String?
        let ipaPath: String?
    }

    private static func unpackRemoteArtifacts(
        response: RemoteBuildResponse,
        project: LCStudioProjectInfo,
        projectDir: URL
    ) throws -> UnpackedArtifacts {
        let fm = FileManager.default
        let buildDir = projectDir.appendingPathComponent(".build", isDirectory: true)
        try fm.createDirectory(at: buildDir, withIntermediateDirectories: true)

        let moduleName = LCStudioBundlePackager.makeExecutableName(from: project.name)
        var appPath: String? = nil
        var dylibPath: String? = nil
        var frameworkPath: String? = nil
        var ipaPath: String? = nil

        if let appZipB64 = response.appZipBase64, !appZipB64.isEmpty,
           let zipData = Data(base64Encoded: appZipB64, options: .ignoreUnknownCharacters) {
            appPath = try extractAppBundle(fromArchiveData: zipData, moduleName: moduleName, into: buildDir, fileManager: fm)
        }

        if let fwZipB64 = response.frameworkZipBase64, !fwZipB64.isEmpty,
           let zipData = Data(base64Encoded: fwZipB64, options: .ignoreUnknownCharacters) {
            frameworkPath = try extractFrameworkBundle(fromArchiveData: zipData, moduleName: moduleName, into: buildDir, fileManager: fm)
        }

        if let dylibB64 = response.dylibBase64, !dylibB64.isEmpty,
           let dylibData = Data(base64Encoded: dylibB64, options: .ignoreUnknownCharacters) {
            let destURL = buildDir.appendingPathComponent("\(moduleName).dylib")
            try dylibData.write(to: destURL, options: .atomic)
            dylibPath = destURL.path
        }

        if let ipaB64 = response.ipaBase64, !ipaB64.isEmpty,
           let ipaData = Data(base64Encoded: ipaB64, options: .ignoreUnknownCharacters) {
            let destURL = buildDir.appendingPathComponent("\(moduleName).ipa")
            try ipaData.write(to: destURL, options: .atomic)
            ipaPath = destURL.path

            // If the builder only returned an IPA, also extract Payload/*.app for zero-zip install.
            if appPath == nil {
                appPath = try? extractAppBundle(fromArchiveData: ipaData, moduleName: moduleName, into: buildDir, fileManager: fm)
            }
        }

        return UnpackedArtifacts(appPath: appPath, dylibPath: dylibPath, frameworkPath: frameworkPath, ipaPath: ipaPath)
    }

    private static func extractFrameworkBundle(
        fromArchiveData archiveData: Data,
        moduleName: String,
        into buildDir: URL,
        fileManager fm: FileManager
    ) throws -> String? {
        let tempWork = fm.temporaryDirectory.appendingPathComponent("LCRemoteFW-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempWork, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempWork) }

        let tempZip = tempWork.appendingPathComponent("framework.zip")
        let extractDir = tempWork.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        try archiveData.write(to: tempZip, options: .atomic)

        if let extractError = LCExtractArchiveAtPath(
            tempZip.path,
            extractDir.path,
            [.skipUnsafeLinks, .normalizePermissions],
            nil
        ) {
            throw LCStudioBuildError.remoteBuilderFailed("Failed to extract compiled framework archive: \(extractError)")
        }

        guard let items = try? fm.contentsOfDirectory(
            at: extractDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ),
        let foundFW = items.first(where: { item in
            let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return vals?.isDirectory == true
                && vals?.isSymbolicLink != true
                && item.lastPathComponent.hasSuffix(".framework")
        }) else {
            return nil
        }

        let targetName = foundFW.lastPathComponent.hasSuffix(".framework")
            ? foundFW.lastPathComponent
            : "\(moduleName).framework"
        let destFWURL = buildDir.appendingPathComponent(targetName, isDirectory: true)
        if fm.fileExists(atPath: destFWURL.path) {
            try fm.removeItem(at: destFWURL)
        }
        try fm.copyItem(at: foundFW, to: destFWURL)
        return destFWURL.path
    }

    private static func extractAppBundle(
        fromArchiveData archiveData: Data,
        moduleName: String,
        into buildDir: URL,
        fileManager fm: FileManager
    ) throws -> String? {
        let tempWork = fm.temporaryDirectory.appendingPathComponent("LCRemoteApp-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempWork, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempWork) }

        let tempZip = tempWork.appendingPathComponent("artifact.zip")
        let extractDir = tempWork.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        try archiveData.write(to: tempZip, options: .atomic)

        if let extractError = LCExtractArchiveAtPath(
            tempZip.path,
            extractDir.path,
            [.skipUnsafeLinks, .normalizePermissions],
            nil
        ) {
            throw LCStudioBuildError.remoteBuilderFailed("Failed to extract compiled app archive: \(extractError)")
        }

        guard let foundApp = findFirstAppBundle(in: extractDir, fileManager: fm) else {
            return nil
        }

        let targetName = foundApp.lastPathComponent.hasSuffix(".app")
            ? foundApp.lastPathComponent
            : "\(moduleName).app"
        let destAppURL = buildDir.appendingPathComponent(targetName, isDirectory: true)
        if fm.fileExists(atPath: destAppURL.path) {
            try fm.removeItem(at: destAppURL)
        }
        try fm.copyItem(at: foundApp, to: destAppURL)

        if let execURL = LCBoundedFileReader.resolveMachOExecutableURL(for: destAppURL) {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)
        }
        return destAppURL.path
    }

    private static func findFirstAppBundle(in root: URL, fileManager fm: FileManager) -> URL? {
        let payloadDir = root.appendingPathComponent("Payload", isDirectory: true)
        for searchDir in [payloadDir, root] {
            guard let items = try? fm.contentsOfDirectory(
                at: searchDir,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            if let match = items.first(where: { item in
                let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                return vals?.isDirectory == true
                    && vals?.isSymbolicLink != true
                    && item.lastPathComponent.hasSuffix(".app")
                    && !item.lastPathComponent.hasPrefix("._")
            }) {
                return match
            }
        }
        return nil
    }
}

// MARK: - Bundle Packager & Pristine MH_EXECUTE Verifier

enum LCStudioBundlePackager {
    /// Assembles a clean, unpatched `.app` bundle from a compiled `MH_EXECUTE` binary,
    /// writes a standard `Info.plist`, copies `Resources/`, and verifies the packaged
    /// executable remains a pristine `MH_EXECUTE` Mach-O binary.
    static func assembleAppBundle(
        executableURL: URL,
        project: LCStudioProjectInfo,
        projectDir: URL,
        settings: LCStudioBuildSettings,
        destinationAppURL: URL
    ) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: executableURL.path) else {
            throw LCStudioBuildError.invalidExecutable("Compiled executable does not exist at \(executableURL.lastPathComponent).")
        }

        // Verify source executable is a pristine MH_EXECUTE binary before packaging.
        try verifyPristineMachOExecutable(at: executableURL)

        let executableName = makeExecutableName(from: project.name)
        let parentDir = destinationAppURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        if fm.fileExists(atPath: destinationAppURL.path) {
            try fm.removeItem(at: destinationAppURL)
        }
        try fm.createDirectory(at: destinationAppURL, withIntermediateDirectories: true)

        // Copy executable and ensure POSIX 0755 permissions.
        let destExecURL = destinationAppURL.appendingPathComponent(executableName)
        try fm.copyItem(at: executableURL, to: destExecURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destExecURL.path)

        // Merge any custom Resources/Info.plist and copy other resources safely.
        var infoDict: [String: Any] = [:]
        let resourcesDir = projectDir.appendingPathComponent("Resources", isDirectory: true)
        var isResDir: ObjCBool = false
        if fm.fileExists(atPath: resourcesDir.path, isDirectory: &isResDir), isResDir.boolValue {
            let resourceItems = try fm.contentsOfDirectory(
                at: resourcesDir,
                includingPropertiesForKeys: [.isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )
            for item in resourceItems {
                let vals = try? item.resourceValues(forKeys: [.isSymbolicLinkKey])
                if vals?.isSymbolicLink == true { continue }

                let name = item.lastPathComponent
                if name == ".DS_Store" { continue }
                if name == "Info.plist" {
                    if let data = try? Data(contentsOf: item),
                       let parsed = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                        infoDict = parsed
                    }
                    continue
                }

                let destItemURL = destinationAppURL.appendingPathComponent(name)
                if fm.fileExists(atPath: destItemURL.path) {
                    try fm.removeItem(at: destItemURL)
                }
                try fm.copyItem(at: item, to: destItemURL)
            }
        }

        let marketingVersion = settings.marketingVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let minOS = settings.minimumIOSVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let sdkVer = settings.sdkVersion.trimmingCharacters(in: .whitespacesAndNewlines)

        if infoDict["CFBundleDevelopmentRegion"] == nil {
            infoDict["CFBundleDevelopmentRegion"] = "en"
        }
        infoDict["CFBundleDisplayName"] = project.name
        infoDict["CFBundleExecutable"] = executableName
        infoDict["CFBundleIdentifier"] = project.bundleIdentifier
        infoDict["CFBundleInfoDictionaryVersion"] = "6.0"
        infoDict["CFBundleName"] = executableName
        infoDict["CFBundlePackageType"] = "APPL"
        infoDict["CFBundleShortVersionString"] = marketingVersion.isEmpty ? "1.0" : marketingVersion
        infoDict["CFBundleVersion"] = String(max(1, settings.buildNumber))
        infoDict["LSRequiresIPhoneOS"] = true
        infoDict["MinimumOSVersion"] = minOS.isEmpty ? project.minimumIOSVersion : minOS
        infoDict["DTPlatformName"] = "iphoneos"
        if !sdkVer.isEmpty {
            infoDict["DTSDKName"] = "iphoneos\(sdkVer)"
        }
        if infoDict["UIDeviceFamily"] == nil {
            infoDict["UIDeviceFamily"] = [1, 2]
        }
        if infoDict["UILaunchScreen"] == nil && infoDict["UILaunchStoryboardName"] == nil {
            infoDict["UILaunchScreen"] = [String: Any]()
        }
        if infoDict["UISupportedInterfaceOrientations"] == nil {
            infoDict["UISupportedInterfaceOrientations"] = [
                "UIInterfaceOrientationPortrait",
                "UIInterfaceOrientationLandscapeLeft",
                "UIInterfaceOrientationLandscapeRight",
            ]
        }

        for (key, value) in settings.infoPlistEntries {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty, let safeValue = LCStudioArtifactPackager.plistSafeObject(from: value) {
                infoDict[trimmedKey] = safeValue
            }
        }

        for (key, value) in settings.usageDescriptions {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty && !trimmedValue.isEmpty {
                infoDict[trimmedKey] = trimmedValue
            }
        }

        let plistData = try PropertyListSerialization.data(
            fromPropertyList: infoDict,
            format: .xml,
            options: 0
        )
        try plistData.write(to: destinationAppURL.appendingPathComponent("Info.plist"), options: .atomic)

        // Final integrity check on the packaged executable.
        try verifyPristineMachOExecutable(at: destExecURL)
    }

    /// Reads the Mach-O header(s) via bounded POSIX `pread(2)` (`LCBoundedFileReader`)
    /// and verifies every slice has `filetype == MH_EXECUTE`, rejecting LiveContainer-patched
    /// `MH_DYLIB` binaries and non-Mach-O files.
    static func verifyPristineMachOExecutable(at executableURL: URL) throws {
        let reader: LCBoundedFileReader
        do {
            reader = try LCBoundedFileReader(url: executableURL)
        } catch {
            throw LCStudioBuildError.invalidExecutable(error.localizedDescription)
        }

        guard reader.fileSize >= 28 else {
            throw LCStudioBuildError.invalidExecutable("File is too small (\(reader.fileSize) bytes) to be a valid Mach-O binary.")
        }

        let magicLE = try reader.readUInt32(offset: 0, bigEndian: false)
        let magicBE = try reader.readUInt32(offset: 0, bigEndian: true)

        if magicBE == FAT_MAGIC || magicBE == FAT_MAGIC_64 {
            let nfat = try reader.readUInt32(offset: 4, bigEndian: true)
            guard nfat >= 1 && nfat <= 32 else {
                throw LCStudioBuildError.invalidExecutable("Invalid universal Mach-O architecture count (\(nfat)).")
            }

            let isFat64 = (magicBE == FAT_MAGIC_64)
            let entrySize: UInt64 = isFat64 ? 32 : 20

            for index in 0..<UInt64(nfat) {
                let entryOffset = 8 + index * entrySize
                let sliceOffset: UInt64
                if isFat64 {
                    sliceOffset = try reader.readUInt64(offset: entryOffset + 8, bigEndian: true)
                } else {
                    sliceOffset = UInt64(try reader.readUInt32(offset: entryOffset + 8, bigEndian: true))
                }
                try verifyThinMachOSlice(reader: reader, sliceOffset: sliceOffset, sliceDescription: "slice \(index)")
            }
            return
        }

        if magicLE == MH_MAGIC_64 || magicLE == MH_MAGIC || magicLE == MH_CIGAM_64 || magicLE == MH_CIGAM {
            try verifyThinMachOSlice(reader: reader, sliceOffset: 0, sliceDescription: "main binary")
            return
        }

        throw LCStudioBuildError.invalidExecutable("Unrecognized Mach-O magic header (0x\(String(format: "%08X", magicLE))).")
    }

    private static func verifyThinMachOSlice(
        reader: LCBoundedFileReader,
        sliceOffset: UInt64,
        sliceDescription: String
    ) throws {
        let sliceMagicLE = try reader.readUInt32(offset: sliceOffset, bigEndian: false)
        let isBigEndianSlice: Bool
        switch sliceMagicLE {
        case MH_MAGIC_64, MH_MAGIC:
            isBigEndianSlice = false
        case MH_CIGAM_64, MH_CIGAM:
            isBigEndianSlice = true
        default:
            throw LCStudioBuildError.invalidExecutable("Invalid Mach-O magic in \(sliceDescription).")
        }

        let fileType = try reader.readUInt32(offset: sliceOffset + 12, bigEndian: isBigEndianSlice)
        if fileType == UInt32(MH_DYLIB) {
            throw LCStudioBuildError.patchedDylibExecutableRejected
        }
        guard fileType == UInt32(MH_EXECUTE) else {
            throw LCStudioBuildError.invalidExecutable(
                "Mach-O \(sliceDescription) has filetype \(fileType), expected MH_EXECUTE (\(MH_EXECUTE))."
            )
        }
    }

    static func makeExecutableName(from projectName: String) -> String {
        let parts = projectName
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let joined = parts.map { part -> String in
            guard let first = part.first else { return "" }
            return String(first).uppercased() + part.dropFirst()
        }.joined()
        if joined.isEmpty {
            return "StudioApp"
        }
        if let first = joined.first, first.isNumber {
            return "App\(joined)"
        }
        return String(joined.prefix(64))
    }

    static func sanitizeExportComponent(_ raw: String, fallback: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.controlCharacters)
        let cleaned = raw
            .components(separatedBy: invalid)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "-")
        return cleaned.isEmpty ? fallback : String(cleaned.prefix(80))
    }
}

// MARK: - Standalone IPA Exporter

enum LCStudioIPAExporter {
    /// Verifies the `.app` bundle's main executable is a pristine `MH_EXECUTE` binary
    /// (rejecting LiveContainer-patched `MH_DYLIB` executables) and zips `Payload/<App>.app`
    /// into `tmp/LCExports/<SafeName>-v<ver>.ipa` via `LCCreateZipArchive`.
    static func exportStandaloneIPA(
        appBundleURL: URL,
        project: LCStudioProjectInfo,
        settings: LCStudioBuildSettings
    ) throws -> URL {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: appBundleURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw LCStudioBuildError.noBuildArtifact("Compiled .app bundle not found at \(appBundleURL.lastPathComponent).")
        }
        let bundleVals = try? appBundleURL.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard bundleVals?.isSymbolicLink != true else {
            throw LCStudioBuildError.packagingFailed("App bundle cannot be a symbolic link.")
        }

        guard let executableURL = LCBoundedFileReader.resolveMachOExecutableURL(for: appBundleURL) else {
            throw LCStudioBuildError.invalidExecutable("Unable to locate main Mach-O executable inside \(appBundleURL.lastPathComponent).")
        }

        // Strict guarantee: reject LiveContainer-patched MH_DYLIB executables!
        try LCStudioBundlePackager.verifyPristineMachOExecutable(at: executableURL)

        let safeName = LCStudioBundlePackager.sanitizeExportComponent(project.name, fallback: "StudioApp")
        let safeVersion = LCStudioBundlePackager.sanitizeExportComponent(settings.marketingVersion, fallback: "1.0")
        let exportURL = try lcExportArtifactFileURL(fileName: "\(safeName)-v\(safeVersion).ipa", fileManager: fm)

        if fm.fileExists(atPath: exportURL.path) {
            try fm.removeItem(at: exportURL)
        }

        let appFolderName = appBundleURL.lastPathComponent.hasSuffix(".app")
            ? appBundleURL.lastPathComponent
            : "\(safeName).app"

        let mappings: [[String: Any]] = [[
            "sourcePath": appBundleURL.path,
            "archivePrefix": "Payload/\(appFolderName)",
            "skipSymlinks": false,
            "excludedNames": [
                "LCAppInfo.plist",
                "LCAppIconLight.png",
                "LCAppIconDark.png",
                "LiveContainer.tmp",
                "LCUserData",
                ".DS_Store",
            ],
        ]]

        if let archiveError = LCCreateZipArchive(exportURL.path, mappings) {
            try? fm.removeItem(at: exportURL)
            throw LCStudioBuildError.packagingFailed(archiveError)
        }

        guard fm.fileExists(atPath: exportURL.path) else {
            throw LCStudioBuildError.packagingFailed("IPA archive was not written to \(exportURL.lastPathComponent).")
        }

        return exportURL
    }
}

// MARK: - Studio Build Manager

@MainActor
@Observable
final class LCStudioBuildManager: LCAgentBuildBridge {
    static let shared = LCStudioBuildManager()

    private(set) var isBuilding = false
    private(set) var buildStatus = ""
    private(set) var currentPhaseProgress: Double = 0
    private(set) var lastBuildByProject: [String: LCStudioBuildResult] = [:]
    private(set) var buildHistory: [LCStudioBuildResult] = []
    private(set) var toolchainAvailability: LCStudioToolchainAvailability
    @ObservationIgnored private var activeBuildTask: Task<LCStudioBuildResult, Never>?
    @ObservationIgnored private static let maxBuildHistoryCount = 25

    private init() {
        self.toolchainAvailability = LCStudioToolchainAvailability.detect()

        // Register asynchronously as LCAgentSessionManager's buildBridge to avoid any singleton init cycle.
        Task { @MainActor [weak self] in
            guard let self else { return }
            if LCAgentSessionManager.shared.buildBridge == nil {
                LCAgentSessionManager.shared.buildBridge = self
            }
        }
    }

    func refreshToolchainAvailability() {
        toolchainAvailability = LCStudioToolchainAvailability.detect()
    }

    // MARK: - Mac Companion LAN Build Server Script

    /// Self-contained Python 3 LAN build daemon users can copy and run on any Mac
    /// with Xcode 27 installed to compile, sign, and stream `.app`/`.dylib`/`.ipa`
    /// artifacts straight back to LiveContainer Studio on iPhone.
    var macCompanionServerScript: String {
        #"""
        #!/usr/bin/env python3
        """LiveContainer Studio — Mac Companion LAN Xcode Builder
        Run on any Mac with Xcode 27 installed:
            python3 lc_studio_builder.py --port 8787 --token my-secret
        Then enter http://<your-mac-lan-ip>:8787 in Builder → Settings → Toolchain.
        """
        import argparse
        import base64
        import hmac
        import json
        import os
        import plistlib
        import re
        import shlex
        import shutil
        import socket
        import subprocess
        import tempfile
        import zipfile
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        from pathlib import Path

        HOOK_SHIM_HEADER = """/* LCModuleHookShim.h — Clean-room C/ObjC runtime hook declarations (MIT/BSD) */
        #ifndef LC_MODULE_HOOK_SHIM_H
        #define LC_MODULE_HOOK_SHIM_H
        #include <stddef.h>
        #include <stdint.h>
        #include <stdbool.h>
        #include <objc/runtime.h>
        #ifdef __cplusplus
        extern "C" {
        #endif
        typedef const void *MSImageRef;
        MSImageRef MSGetImageByName(const char *file) __attribute__((weak_import));
        void *MSFindSymbol(MSImageRef image, const char *name) __attribute__((weak_import));
        void MSHookFunction(void *symbol, void *replace, void **result) __attribute__((weak_import));
        void MSHookMessageEx(Class _class, SEL message, IMP hook, IMP *old) __attribute__((weak_import));
        #ifndef LC_MODULE_CONSTRUCTOR
        #define LC_MODULE_CONSTRUCTOR __attribute__((constructor))
        #endif
        #ifdef __cplusplus
        }
        #endif
        #endif
        """


        def sanitize_ident(name: str) -> str:
            parts = [p for p in re.split(r"[^A-Za-z0-9]+", name) if p]
            joined = "".join(p[0].upper() + p[1:] for p in parts) or "StudioApp"
            return ("App" + joined) if joined[0].isdigit() else joined[:64]


        def safe_join(root: Path, rel: str) -> Path:
            rel_clean = rel.strip().lstrip("/")
            if not rel_clean or "\\" in rel_clean or "\x00" in rel_clean:
                raise ValueError(f"Unsafe relative path: {rel}")
            target = (root / rel_clean).resolve()
            root_resolved = root.resolve()
            if root_resolved != target and root_resolved not in target.parents:
                raise ValueError(f"Path traversal blocked: {rel}")
            return target


        def sanitize_plist_val(value):
            if value is None:
                return None
            if isinstance(value, (str, bool, int, float)):
                return value
            if isinstance(value, list):
                return [x for x in (sanitize_plist_val(v) for v in value) if x is not None]
            if isinstance(value, dict):
                out = {}
                for k, v in value.items():
                    sv = sanitize_plist_val(v)
                    if sv is not None:
                        out[str(k)] = sv
                return out
            return str(value)


        def zip_directory(src_dir: Path, zip_path: Path, prefix: str) -> None:
            with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
                for path in sorted(src_dir.rglob("*")):
                    if path.is_symlink() or path.name == ".DS_Store":
                        continue
                    arcname = f"{prefix}/{path.relative_to(src_dir).as_posix()}"
                    if path.is_dir():
                        zf.writestr(arcname + "/", "")
                    else:
                        zf.write(path, arcname)


        def build_project(payload: dict) -> dict:
            project = payload.get("project") or {}
            settings = payload.get("settings") or {}
            files = payload.get("files") or []

            app_name = project.get("name") or "StudioApp"
            bundle_id = project.get("bundleIdentifier") or "com.livecontainer.studio.app"
            exec_name = sanitize_ident(app_name)
            target_type = settings.get("targetType") or "app"
            min_ios = (settings.get("minimumIOSVersion") or project.get("minimumIOSVersion") or "17.0").strip()
            swift_ver = (settings.get("swiftLanguageVersion") or "6").strip()
            strict_conc = (settings.get("strictConcurrency") or "complete").strip().lower()
            opt_level = (settings.get("optimizationLevel") or "debug").strip().lower()
            low_mem = bool(settings.get("lowMemoryMode") or False)
            conditions = [str(c).strip() for c in (settings.get("customCompilationConditions") or []) if str(c).strip()]
            extra_ld = [str(f).strip() for f in (settings.get("extraLinkerFlags") or []) if str(f).strip()]
            linked_fws = [str(f).strip() for f in (settings.get("linkedFrameworks") or []) if str(f).strip()]
            swift_flags = [str(f).strip() for f in (settings.get("swiftFlags") or []) if str(f).strip()]
            c_flags = [str(f).strip() for f in (settings.get("cFlags") or []) if str(f).strip()]
            bridging_hdr_rel = (settings.get("bridgingHeaderPath") or "").strip()
            info_entries = settings.get("infoPlistEntries") or {}
            marketing_ver = (settings.get("marketingVersion") or "1.0").strip() or "1.0"
            build_num = str(max(1, int(settings.get("buildNumber") or 1)))
            usage_descs = settings.get("usageDescriptions") or {}

            sdk_path = subprocess.check_output(
                ["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True
            ).strip()
            sdk_ver = subprocess.check_output(
                ["xcrun", "--sdk", "iphoneos", "--show-sdk-version"], text=True
            ).strip()

            with tempfile.TemporaryDirectory(prefix="lc_studio_build_") as tmp:
                work = Path(tmp)
                src_root = work / "project"
                out_dir = work / "out"
                obj_dir = work / "obj"
                include_dir = work / "include"
                src_root.mkdir()
                out_dir.mkdir()
                obj_dir.mkdir()
                include_dir.mkdir()

                for item in files:
                    rel = item.get("relativePath") or ""
                    b64 = item.get("base64Content") or ""
                    dest = safe_join(src_root, rel)
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    dest.write_bytes(base64.b64decode(b64))

                is_dylib = target_type in ("module_dylib", "tweak_dylib")
                is_framework = target_type == "framework"
                include_tests = target_type == "swift_tests"

                if is_dylib:
                    (include_dir / "LCModuleHookShim.h").write_text(HOOK_SHIM_HEADER)
                    (include_dir / "substrate.h").write_text(HOOK_SHIM_HEADER)
                    (include_dir / "CydiaSubstrate").mkdir(exist_ok=True)
                    (include_dir / "CydiaSubstrate" / "CydiaSubstrate.h").write_text(HOOK_SHIM_HEADER)

                def is_source_included(p: Path) -> bool:
                    return (
                        ".build" not in p.parts
                        and "agent" not in p.parts
                        and "Resources" not in p.parts
                        and (include_tests or "Tests" not in p.parts)
                    )

                swift_files = sorted(str(p) for p in src_root.rglob("*.swift") if is_source_included(p))
                c_exts = {".c", ".m", ".mm", ".cpp", ".cc", ".cxx"}
                c_files = sorted(p for p in src_root.rglob("*") if p.is_file() and p.suffix.lower() in c_exts and is_source_included(p))

                if not swift_files and not c_files:
                    return {
                        "succeeded": False,
                        "rawLog": "error: No .swift, .c, .m, .mm, or .cpp source files uploaded for compilation.\n",
                        "sdkVersion": sdk_ver,
                        "minimumIOSVersion": min_ios,
                        "backendUsed": f"Mac Xcode Builder (SDK {sdk_ver})",
                    }

                raw_log = ""
                c_objects: list[str] = []
                has_cpp = any(p.suffix.lower() in (".cpp", ".cc", ".cxx", ".mm") for p in c_files)

                if opt_level in ("release", "speed", "-o", "o"):
                    swift_opt, clang_opt, is_opt = "-O", "-O2", True
                elif opt_level in ("size", "osize", "-osize", "-oz", "oz"):
                    swift_opt, clang_opt, is_opt = "-Osize", "-Oz", True
                else:
                    swift_opt, clang_opt, is_opt = "-Onone", "-O0", False

                # 1. Compile C / ObjC / C++ / ObjC++ sources via xcrun clang/clang++
                for idx, cf in enumerate(c_files):
                    ext = cf.suffix.lower()
                    is_objc = ext in (".m", ".mm")
                    is_cpp = ext in (".cpp", ".cc", ".cxx", ".mm")
                    obj_path = obj_dir / f"c_unit_{idx}_{cf.stem}.o"
                    c_cmd = [
                        "xcrun", "--sdk", "iphoneos", "clang++" if is_cpp else "clang",
                        "-c",
                        "-Wall",
                        "-Wextra",
                        "-target", f"arm64-apple-ios{min_ios}",
                        "-isysroot", sdk_path,
                        clang_opt,
                        "-I", str(src_root),
                        "-I", str(src_root / "Sources"),
                        "-I", str(src_root / "Headers"),
                        "-I", str(include_dir),
                    ]
                    if is_objc:
                        c_cmd += ["-fobjc-arc", "-Warc-retain-cycles"]
                    if is_cpp:
                        c_cmd.append("-std=c++20")
                    if not is_opt and not low_mem:
                        c_cmd += ["-g", "-DDEBUG"]
                    for cond in conditions:
                        c_cmd.append(f"-D{cond}")
                    for flag in c_flags:
                        c_cmd += shlex.split(flag)
                    c_cmd += [str(cf), "-o", str(obj_path)]

                    c_proc = subprocess.run(c_cmd, cwd=str(src_root), capture_output=True, text=True)
                    c_out = (c_proc.stdout or "") + (c_proc.stderr or "")
                    c_out = c_out.replace(str(src_root.resolve()) + "/", "").replace(str(src_root) + "/", "")
                    raw_log += c_out
                    if c_proc.returncode != 0 or not obj_path.exists():
                        return {
                            "succeeded": False,
                            "rawLog": raw_log or f"clang exited with status {c_proc.returncode}\n",
                            "sdkVersion": sdk_ver,
                            "minimumIOSVersion": min_ios,
                            "backendUsed": f"Mac Xcode Builder (SDK {sdk_ver})",
                        }
                    c_objects.append(str(obj_path))

                # 2. Compile Swift and/or link final binary
                out_bin = out_dir / (f"{exec_name}.dylib" if (is_dylib or is_framework) else exec_name)
                if swift_files:
                    cmd = [
                        "xcrun", "--sdk", "iphoneos", "swiftc",
                        "-sdk", sdk_path,
                        "-target", f"arm64-apple-ios{min_ios}",
                        "-module-name", exec_name,
                        "-parse-as-library",
                        "-swift-version", swift_ver,
                        "-I", str(include_dir),
                    ]
                    if strict_conc in ("minimal", "targeted", "complete"):
                        cmd += ["-strict-concurrency=" + strict_conc]
                    cmd.append(swift_opt)
                    if not is_opt and not low_mem:
                        cmd += ["-g", "-D", "DEBUG"]
                    elif not is_opt:
                        cmd += ["-D", "DEBUG"]
                    for cond in conditions:
                        if cond != "DEBUG" or is_opt:
                            cmd += ["-D", cond]
                    if bridging_hdr_rel:
                        bh_path = safe_join(src_root, bridging_hdr_rel)
                        if bh_path.is_file():
                            cmd += ["-import-objc-header", str(bh_path)]
                    if is_dylib:
                        cmd += ["-emit-library", "-Xlinker", "-install_name", "-Xlinker", f"@rpath/{exec_name}.dylib"]
                    elif is_framework:
                        cmd += ["-emit-library", "-Xlinker", "-install_name", "-Xlinker", f"@rpath/{exec_name}.framework/{exec_name}"]
                    elif include_tests:
                        cmd += ["-enable-testing"]
                    for flag in swift_flags:
                        cmd += shlex.split(flag)
                    for fw in linked_fws:
                        fw_name = fw[:-10] if fw.endswith(".framework") else fw
                        if fw_name:
                            cmd += ["-framework", fw_name]
                    if has_cpp:
                        cmd += ["-Xlinker", "-lc++"]
                    for flag in extra_ld:
                        for tok in shlex.split(flag):
                            cmd += ["-Xlinker", tok]
                    cmd += swift_files + c_objects + ["-o", str(out_bin)]
                else:
                    cmd = [
                        "xcrun", "--sdk", "iphoneos", "clang++" if has_cpp else "clang",
                        "-target", f"arm64-apple-ios{min_ios}",
                        "-isysroot", sdk_path,
                        "-ObjC",
                        "-framework", "Foundation",
                        "-framework", "UIKit",
                    ]
                    if is_dylib:
                        cmd += ["-dynamiclib", "-install_name", f"@rpath/{exec_name}.dylib"]
                    elif is_framework:
                        cmd += ["-dynamiclib", "-install_name", f"@rpath/{exec_name}.framework/{exec_name}"]
                    for fw in linked_fws:
                        fw_name = fw[:-10] if fw.endswith(".framework") else fw
                        if fw_name:
                            cmd += ["-framework", fw_name]
                    for flag in extra_ld:
                        cmd += shlex.split(flag)
                    cmd += c_objects + ["-o", str(out_bin)]

                proc = subprocess.run(cmd, cwd=str(src_root), capture_output=True, text=True)
                step_log = (proc.stdout or "") + (proc.stderr or "")
                step_log = step_log.replace(str(src_root.resolve()) + "/", "").replace(str(src_root) + "/", "")
                raw_log += step_log

                if proc.returncode != 0 or not out_bin.exists():
                    return {
                        "succeeded": False,
                        "rawLog": raw_log or f"compiler exited with status {proc.returncode}\n",
                        "sdkVersion": sdk_ver,
                        "minimumIOSVersion": min_ios,
                        "backendUsed": f"Mac Xcode Builder (SDK {sdk_ver})",
                    }

                if is_dylib:
                    subprocess.run(["codesign", "--force", "--sign", "-", str(out_bin)], check=False)
                    return {
                        "succeeded": True,
                        "rawLog": raw_log + f"\nBuilt {exec_name}.dylib (SDK {sdk_ver}).\n",
                        "dylibBase64": base64.b64encode(out_bin.read_bytes()).decode("ascii"),
                        "sdkVersion": sdk_ver,
                        "minimumIOSVersion": min_ios,
                        "backendUsed": f"Mac Xcode Builder (SDK {sdk_ver})",
                    }

                if is_framework:
                    fw_dir = out_dir / f"{exec_name}.framework"
                    headers_dir = fw_dir / "Headers"
                    modules_dir = fw_dir / "Modules"
                    headers_dir.mkdir(parents=True)
                    modules_dir.mkdir(parents=True)
                    dest_fw_bin = fw_dir / exec_name
                    shutil.copy2(out_bin, dest_fw_bin)
                    os.chmod(dest_fw_bin, 0o755)
                    copied_hdrs: list[str] = []
                    for h_root in (src_root / "Headers", src_root / "Include", src_root / "Sources"):
                        if h_root.is_dir():
                            for hp in sorted(h_root.rglob("*.h")):
                                if not hp.is_symlink() and hp.name not in copied_hdrs:
                                    shutil.copy2(hp, headers_dir / hp.name)
                                    copied_hdrs.append(hp.name)
                    umbrella = f"{exec_name}.h"
                    if not (headers_dir / umbrella).exists():
                        u_lines = [f"// Umbrella header for {exec_name}.framework", "#import <Foundation/Foundation.h>", ""]
                        for h in copied_hdrs:
                            if h != umbrella:
                                u_lines.append(f"#import <{exec_name}/{h}>")
                        (headers_dir / umbrella).write_text("\n".join(u_lines) + "\n")
                    (modules_dir / "module.modulemap").write_text(
                        f'framework module {exec_name} {{\n  umbrella header "{umbrella}"\n  export *\n  module * {{ export * }}\n}}\n'
                    )
                    fw_info: dict = {
                        "CFBundleDevelopmentRegion": "en",
                        "CFBundleExecutable": exec_name,
                        "CFBundleIdentifier": bundle_id,
                        "CFBundleInfoDictionaryVersion": "6.0",
                        "CFBundleName": exec_name,
                        "CFBundlePackageType": "FMWK",
                        "CFBundleShortVersionString": marketing_ver,
                        "CFBundleVersion": build_num,
                        "MinimumOSVersion": min_ios,
                        "DTPlatformName": "iphoneos",
                        "DTSDKName": f"iphoneos{sdk_ver}",
                    }
                    for k, v in info_entries.items():
                        sv = sanitize_plist_val(v)
                        if str(k).strip() and sv is not None:
                            fw_info[str(k).strip()] = sv
                    (fw_dir / "Info.plist").write_bytes(plistlib.dumps(fw_info, fmt=plistlib.FMT_XML))
                    subprocess.run(["codesign", "--force", "--sign", "-", str(fw_dir)], check=False)
                    fw_zip = out_dir / f"{exec_name}.framework.zip"
                    zip_directory(fw_dir, fw_zip, f"{exec_name}.framework")
                    return {
                        "succeeded": True,
                        "rawLog": raw_log + f"\nBuilt {exec_name}.framework (SDK {sdk_ver}).\n",
                        "frameworkZipBase64": base64.b64encode(fw_zip.read_bytes()).decode("ascii"),
                        "sdkVersion": sdk_ver,
                        "minimumIOSVersion": min_ios,
                        "backendUsed": f"Mac Xcode Builder (SDK {sdk_ver})",
                    }

                app_dir = out_dir / f"{exec_name}.app"
                app_dir.mkdir()
                dest_exec = app_dir / exec_name
                shutil.copy2(out_bin, dest_exec)
                os.chmod(dest_exec, 0o755)

                info: dict = {}
                res_dir = src_root / "Resources"
                if res_dir.is_dir():
                    for item in res_dir.iterdir():
                        if item.name == ".DS_Store" or item.is_symlink():
                            continue
                        if item.name == "Info.plist":
                            try:
                                info = plistlib.loads(item.read_bytes())
                            except Exception:
                                info = {}
                            continue
                        dest_item = app_dir / item.name
                        if item.is_dir():
                            shutil.copytree(item, dest_item, dirs_exist_ok=True)
                        else:
                            shutil.copy2(item, dest_item)

                info.setdefault("CFBundleDevelopmentRegion", "en")
                info["CFBundleDisplayName"] = app_name
                info["CFBundleExecutable"] = exec_name
                info["CFBundleIdentifier"] = bundle_id
                info["CFBundleInfoDictionaryVersion"] = "6.0"
                info["CFBundleName"] = exec_name
                info["CFBundlePackageType"] = "APPL"
                info["CFBundleShortVersionString"] = marketing_ver
                info["CFBundleVersion"] = build_num
                info["LSRequiresIPhoneOS"] = True
                info["MinimumOSVersion"] = min_ios
                info["DTPlatformName"] = "iphoneos"
                info["DTSDKName"] = f"iphoneos{sdk_ver}"
                info.setdefault("UIDeviceFamily", [1, 2])
                if "UILaunchScreen" not in info and "UILaunchStoryboardName" not in info:
                    info["UILaunchScreen"] = {}
                for k, v in info_entries.items():
                    sv = sanitize_plist_val(v)
                    if str(k).strip() and sv is not None:
                        info[str(k).strip()] = sv
                for k, v in usage_descs.items():
                    if str(k).strip() and str(v).strip():
                        info[str(k).strip()] = str(v).strip()

                (app_dir / "Info.plist").write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_XML))
                subprocess.run(["codesign", "--force", "--sign", "-", str(app_dir)], check=False)

                app_zip = out_dir / f"{exec_name}.app.zip"
                ipa_zip = out_dir / f"{exec_name}.ipa"
                zip_directory(app_dir, app_zip, f"{exec_name}.app")
                zip_directory(app_dir, ipa_zip, f"Payload/{exec_name}.app")

                return {
                    "succeeded": True,
                    "rawLog": raw_log + f"\nBuilt {exec_name}.app & IPA with Xcode iPhoneOS SDK {sdk_ver}.\n",
                    "appZipBase64": base64.b64encode(app_zip.read_bytes()).decode("ascii"),
                    "ipaBase64": base64.b64encode(ipa_zip.read_bytes()).decode("ascii"),
                    "sdkVersion": sdk_ver,
                    "minimumIOSVersion": min_ios,
                    "backendUsed": f"Mac Xcode Builder (SDK {sdk_ver})",
                }


        def detect_xcode_info() -> tuple[str, list[str]]:
            xcode_ver = ""
            try:
                out = subprocess.check_output(["xcodebuild", "-version"], text=True, stderr=subprocess.DEVNULL)
                lines = [line.strip() for line in out.splitlines() if line.strip()]
                if lines:
                    xcode_ver = lines[0]
            except Exception:
                xcode_ver = ""

            sdks: list[str] = []
            try:
                out = subprocess.check_output(["xcodebuild", "-showsdks"], text=True, stderr=subprocess.DEVNULL)
                for match in re.finditer(r"-sdk\s+(iphoneos[^\s]+)", out):
                    sdk_name = match.group(1).strip()
                    if sdk_name and sdk_name not in sdks:
                        sdks.append(sdk_name)
            except Exception:
                pass
            if not sdks:
                try:
                    ver = subprocess.check_output(
                        ["xcrun", "--sdk", "iphoneos", "--show-sdk-version"],
                        text=True,
                        stderr=subprocess.DEVNULL,
                    ).strip()
                    if ver:
                        sdks.append(f"iphoneos{ver}")
                except Exception:
                    pass
            return xcode_ver, sdks


        def make_handler(expected_token: str, custom_auth_header: str = ""):
            class Handler(BaseHTTPRequestHandler):
                def _send_json(self, status: int, body: dict):
                    raw = json.dumps(body).encode("utf-8")
                    self.send_response(status)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(raw)))
                    self.end_headers()
                    self.wfile.write(raw)

                def _authorized(self) -> bool:
                    if not expected_token:
                        return True
                    auth = self.headers.get("Authorization", "").strip()
                    if auth.lower().startswith("bearer "):
                        candidate = auth[7:].strip()
                        if hmac.compare_digest(candidate, expected_token):
                            return True
                    x_api_key = self.headers.get("X-API-Key", "").strip()
                    if x_api_key and hmac.compare_digest(x_api_key, expected_token):
                        return True
                    header_name = (custom_auth_header or os.environ.get("LC_BUILDER_AUTH_HEADER", "")).strip()
                    if header_name:
                        custom_val = self.headers.get(header_name, "").strip()
                        if custom_val and hmac.compare_digest(custom_val, expected_token):
                            return True
                    return False

                def do_GET(self):
                    if self.path.split("?", 1)[0].rstrip("/") == "/health":
                        if not self._authorized():
                            self._send_json(401, {"ok": False, "error": "Unauthorized token"})
                            return
                        xcode_ver, sdks = detect_xcode_info()
                        self._send_json(
                            200,
                            {
                                "ok": True,
                                "service": "livecontainer-studio-builder",
                                "xcode": xcode_ver,
                                "sdks": sdks,
                            },
                        )
                        return
                    self._send_json(404, {"error": "Not found"})

                def do_POST(self):
                    if self.path.split("?", 1)[0].rstrip("/") != "/api/build":
                        self._send_json(404, {"error": "Not found"})
                        return
                    if not self._authorized():
                        self._send_json(401, {"succeeded": False, "error": "Unauthorized token"})
                        return
                    try:
                        length = int(self.headers.get("Content-Length", "0"))
                        payload = json.loads(self.rfile.read(length).decode("utf-8"))
                        result = build_project(payload)
                        self._send_json(200, result)
                    except Exception as exc:
                        self._send_json(500, {"succeeded": False, "rawLog": f"error: {exc}\n", "error": str(exc)})

            return Handler


        def detect_lan_ip() -> str:
            try:
                s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                s.connect(("8.8.8.8", 80))
                ip = s.getsockname()[0]
                s.close()
                return ip
            except Exception:
                return "127.0.0.1"


        if __name__ == "__main__":
            parser = argparse.ArgumentParser(description="LiveContainer Studio Mac Companion Builder")
            parser.add_argument("--host", default="0.0.0.0")
            parser.add_argument("--port", type=int, default=8787)
            parser.add_argument("--token", default=os.environ.get("LC_BUILDER_TOKEN", ""), help="Optional auth token (Bearer, X-API-Key, or LC_BUILDER_AUTH_HEADER)")
            parser.add_argument("--auth-header", default=os.environ.get("LC_BUILDER_AUTH_HEADER", ""), help="Optional custom auth header name (or set LC_BUILDER_AUTH_HEADER)")
            args = parser.parse_args()
            lan_ip = detect_lan_ip()
            print(f"LiveContainer Studio Mac Companion Builder listening on http://{lan_ip}:{args.port}")
            print("Enter that URL in Builder → Settings → Toolchain → Remote Mac Xcode Builder.")
            ThreadingHTTPServer((args.host, args.port), make_handler(args.token, args.auth_header)).serve_forever()
        """#
    }

    // MARK: - Per-Project Build Settings Persistence

    private static let settingsFilename = "build-settings.json"

    func loadSettings(for projectId: String) -> LCStudioBuildSettings {
        let settingsURL = LCStudioProjectStore.projectDirectory(id: projectId)
            .appendingPathComponent(Self.settingsFilename)
        if let data = try? Data(contentsOf: settingsURL),
           var decoded = try? JSONDecoder().decode(LCStudioBuildSettings.self, from: data) {
            let legacyToken = LCAgentKeychain.sanitizeSecret(decoded.remoteBuilderToken)
            if !legacyToken.isEmpty {
                try? LCAgentKeychain.saveRemoteBuilderToken(legacyToken, for: projectId)
                decoded.remoteBuilderToken = ""
                saveSettings(decoded, for: projectId)
            }
            return decoded
        }

        let project = LCStudioProjectStore.loadProject(id: projectId)
        let defaultSDK = LCSDKManager.shared.defaultSDKVersion
        var settings = LCStudioBuildSettings()
        if let projectSDK = project?.sdkVersion.trimmingCharacters(in: .whitespacesAndNewlines),
           !projectSDK.isEmpty {
            settings.sdkVersion = projectSDK
        } else if !defaultSDK.isEmpty {
            settings.sdkVersion = defaultSDK
        }
        if let projectMin = project?.minimumIOSVersion.trimmingCharacters(in: .whitespacesAndNewlines),
           !projectMin.isEmpty {
            settings.minimumIOSVersion = projectMin
        }
        return settings
    }

    func saveSettings(
        _ settings: LCStudioBuildSettings,
        for projectId: String,
        remoteToken: String? = nil
    ) {
        if let remoteToken {
            try? LCAgentKeychain.saveRemoteBuilderToken(remoteToken, for: projectId)
        } else {
            let inlineToken = LCAgentKeychain.sanitizeSecret(settings.remoteBuilderToken)
            if !inlineToken.isEmpty {
                try? LCAgentKeychain.saveRemoteBuilderToken(inlineToken, for: projectId)
            }
        }

        let projectDir = LCStudioProjectStore.projectDirectory(id: projectId)
        guard FileManager.default.fileExists(atPath: projectDir.path) else { return }

        var scrubbed = settings
        scrubbed.remoteBuilderToken = ""

        let settingsURL = projectDir.appendingPathComponent(Self.settingsFilename)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(scrubbed) {
            try? data.write(to: settingsURL, options: .atomic)
            LCStudioProjectStore.touchProjectUpdatedAt(id: projectId)
        }
    }

    func testRemoteBuilderConnection(
        settings: LCStudioBuildSettings,
        projectId: String,
        tokenOverride: String? = nil
    ) async throws -> LCRemoteBuilderTestResult {
        try await LCRemoteBuilderAdapter.testConnection(
            settings: settings,
            projectId: projectId,
            tokenOverride: tokenOverride
        )
    }

    // MARK: - Diagnostics Queries

    func diagnostics(for projectId: String, filePath: String? = nil) -> [LCStudioDiagnostic] {
        guard let result = lastBuildByProject[projectId] else {
            return []
        }
        guard let filePath else {
            return result.diagnostics
        }
        let target = Self.normalizeRelativeFilterPath(filePath)
        guard !target.isEmpty else {
            return result.diagnostics
        }
        return result.diagnostics.filter { diag in
            guard let diagPath = diag.filePath else { return false }
            let normalized = Self.normalizeRelativeFilterPath(diagPath)
            return normalized == target || normalized.hasSuffix("/\(target)")
        }
    }

    // MARK: - Build, Install & Launch Pipeline

    func build(
        projectId: String,
        launchMode: LCStudioLaunchMode = .buildOnly
    ) async -> LCStudioBuildResult {
        await performBuild(projectId: projectId, launchMode: launchMode, optimizationOverride: nil)
    }

    func cancelBuild() {
        guard isBuilding else { return }
        buildStatus = "Cancelling build…"
        activeBuildTask?.cancel()
    }

    func performBuild(
        projectId: String,
        launchMode: LCStudioLaunchMode,
        optimizationOverride: String? = nil,
        clean: Bool = false,
        maxCompileJobsOverride: Int? = nil,
        attachDebug: Bool = true,
        showFloatingOverlay: Bool = true
    ) async -> LCStudioBuildResult {
        let startTime = Date()
        guard !isBuilding else {
            return LCStudioBuildResult(
                projectId: projectId,
                succeeded: false,
                durationSeconds: 0,
                backendUsed: "Studio Build Manager",
                sdkVersion: LCSDKManager.shared.defaultSDKVersion,
                minimumIOSVersion: "17.0",
                diagnostics: [LCStudioDiagnostic(severity: .error, message: LCStudioBuildError.buildAlreadyInProgress.localizedDescription)],
                rawLog: LCStudioBuildError.buildAlreadyInProgress.localizedDescription
            )
        }

        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            let msg = LCStudioBuildError.projectNotFound(projectId).localizedDescription
            return LCStudioBuildResult(
                projectId: projectId,
                succeeded: false,
                durationSeconds: 0,
                backendUsed: "Studio Build Manager",
                sdkVersion: LCSDKManager.shared.defaultSDKVersion,
                minimumIOSVersion: "17.0",
                diagnostics: [LCStudioDiagnostic(severity: .error, message: msg)],
                rawLog: msg
            )
        }

        isBuilding = true
        LCLiveDiagnosticsEngine.shared.cancelDeepChecksForBuild()
        currentPhaseProgress = 0.02
        let task = Task<LCStudioBuildResult, Never> { @MainActor [self] in
            let projectDir = LCStudioProjectStore.projectDirectory(id: projectId)
            var settings = self.loadSettings(for: projectId)
            var effectiveSettings = settings
            if let optimizationOverride, !optimizationOverride.isEmpty {
                effectiveSettings.optimizationLevel = optimizationOverride
            }

            if effectiveSettings.targetType.isLinuxRuntimeTarget {
                self.buildStatus = "Running \(project.name) in Linux OS…"
                let linuxResult = await LCLinuxProjectRunner.runProject(
                    project: project,
                    projectDir: projectDir,
                    settings: effectiveSettings,
                    onProgress: { fraction, status in
                        guard self.isBuilding else { return }
                        self.currentPhaseProgress = max(0, min(0.95, fraction))
                        if !status.isEmpty {
                            self.buildStatus = status
                        }
                    }
                )
                self.lastBuildByProject[projectId] = linuxResult
                self.recordBuildHistory(linuxResult)
                self.currentPhaseProgress = linuxResult.succeeded ? 1.0 : 0
                self.buildStatus = linuxResult.summaryText
                LCLiveDiagnosticsEngine.shared.clearAllStaleFlags()
                return linuxResult
            }

            let resolvedSDK = LCSDKManager.shared.resolveSDK(version: effectiveSettings.sdkVersion)
            self.toolchainAvailability = LCStudioToolchainAvailability.detect()

            let prefs = LCBuilderGlobalPreferences.shared
            let effectiveLowMem = prefs.shouldUseLowMemoryMode(projectLowMemoryMode: effectiveSettings.lowMemoryMode)
            let jobsOverride = maxCompileJobsOverride ?? (effectiveSettings.maxCompileJobs > 0 ? effectiveSettings.maxCompileJobs : nil)
            let effectiveJobs = prefs.resolvedCompileJobs(
                projectOverride: jobsOverride,
                projectLowMemoryMode: effectiveSettings.lowMemoryMode
            )

            let customToolchainTrimmed = prefs.customToolchainURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let (adapter, customLocalPath, customRemoteURL) = self.selectAdapter(
                for: effectiveSettings,
                resolvedSDK: resolvedSDK,
                customToolchainURL: customToolchainTrimmed
            )
            let compileOptions = LCStudioCompileOptions(
                clean: clean,
                maxCompileJobsOverride: jobsOverride,
                lowMemoryMode: effectiveLowMem,
                effectiveCompileJobs: effectiveJobs,
                customToolchainPath: customLocalPath,
                customRemoteURL: customRemoteURL,
                onProgress: { [weak self] fraction, status in
                    guard let manager = self else { return }
                    Task { @MainActor [weak manager] in
                        guard let manager, manager.isBuilding else { return }
                        manager.currentPhaseProgress = max(0, min(0.92, fraction))
                        if !status.isEmpty {
                            manager.buildStatus = status
                        }
                    }
                }
            )

            self.buildStatus = "Compiling \(project.name) with \(adapter.name)…"

            var wasCancelled = false
            var buildResult: LCStudioBuildResult
            do {
                try Task.checkCancellation()
                buildResult = try await adapter.compile(
                    project: project,
                    projectDir: projectDir,
                    settings: effectiveSettings,
                    sdk: resolvedSDK,
                    options: compileOptions
                )
            } catch is CancellationError {
                wasCancelled = true
                buildResult = LCStudioBuildResult(
                    projectId: projectId,
                    succeeded: false,
                    durationSeconds: Date().timeIntervalSince(startTime),
                    backendUsed: adapter.name,
                    sdkVersion: resolvedSDK?.version ?? effectiveSettings.sdkVersion,
                    minimumIOSVersion: effectiveSettings.minimumIOSVersion,
                    diagnostics: [LCStudioDiagnostic(severity: .note, message: "Build cancelled by user.")],
                    rawLog: "Build cancelled by user."
                )
            } catch {
                let errText = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
                var diags = LCDiagnosticsParser.parse(errText, projectRootPath: projectDir.path)
                if diags.isEmpty {
                    diags = [LCStudioDiagnostic(severity: .error, message: errText)]
                }
                buildResult = LCStudioBuildResult(
                    projectId: projectId,
                    succeeded: false,
                    durationSeconds: Date().timeIntervalSince(startTime),
                    backendUsed: adapter.name,
                    sdkVersion: resolvedSDK?.version ?? effectiveSettings.sdkVersion,
                    minimumIOSVersion: effectiveSettings.minimumIOSVersion,
                    diagnostics: diags,
                    rawLog: errText
                )
            }

            if !wasCancelled && Task.isCancelled {
                wasCancelled = true
                buildResult = LCStudioBuildResult(
                    projectId: projectId,
                    succeeded: false,
                    durationSeconds: Date().timeIntervalSince(startTime),
                    backendUsed: adapter.name,
                    sdkVersion: resolvedSDK?.version ?? effectiveSettings.sdkVersion,
                    minimumIOSVersion: effectiveSettings.minimumIOSVersion,
                    diagnostics: [LCStudioDiagnostic(severity: .note, message: "Build cancelled by user.")],
                    rawLog: "Build cancelled by user."
                )
            }

            // Post-build actions on success
            if buildResult.succeeded && !wasCancelled {
                settings.buildNumber = max(1, settings.buildNumber) + 1
                self.saveSettings(settings, for: projectId)

                if effectiveSettings.targetType == .moduleDylib, let dylibPath = buildResult.outputDylibPath {
                    if prefs.autoInstallBuiltModules {
                        self.currentPhaseProgress = 0.94
                        buildResult = await self.installCompiledModuleDylib(
                            dylibPath: dylibPath,
                            priorResult: buildResult
                        )
                    }
                } else if effectiveSettings.targetType == .app,
                          let appPath = buildResult.outputAppPath,
                          (launchMode == .installOnly || launchMode == .installAndStage || launchMode == .installAndMultitask || launchMode == .installAndDebugStudio) {
                    self.currentPhaseProgress = 0.94
                    buildResult = await self.installAndLaunchCompiledApp(
                        appPath: appPath,
                        project: project,
                        launchMode: launchMode,
                        attachDebug: attachDebug,
                        showFloatingOverlay: showFloatingOverlay,
                        priorResult: buildResult
                    )
                }
            }

            self.lastBuildByProject[projectId] = buildResult
            self.recordBuildHistory(buildResult)
            self.currentPhaseProgress = wasCancelled ? 0 : (buildResult.succeeded ? 1.0 : 0)
            self.buildStatus = wasCancelled ? "Build cancelled" : buildResult.summaryText
            LCLiveDiagnosticsEngine.shared.clearAllStaleFlags()
            return buildResult
        }

        activeBuildTask = task
        defer {
            activeBuildTask = nil
            isBuilding = false
        }

        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func recordBuildHistory(_ result: LCStudioBuildResult) {
        buildHistory.insert(result, at: 0)
        if buildHistory.count > Self.maxBuildHistoryCount {
            buildHistory.removeLast(buildHistory.count - Self.maxBuildHistoryCount)
        }
    }

    private func selectAdapter(
        for settings: LCStudioBuildSettings,
        resolvedSDK: LCInstalledSDK?,
        customToolchainURL: String
    ) -> (adapter: any LCStudioCompilerAdapter, customLocalPath: String?, customRemoteURL: String?) {
        switch settings.preferredBackend {
        case .onDevice:
            return (LCOnDeviceToolchainAdapter(), nil, nil)
        case .remoteBuilder:
            return (LCRemoteBuilderAdapter(), nil, nil)
        case .custom:
            let lower = customToolchainURL.lowercased()
            if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
                return (LCRemoteBuilderAdapter(), nil, customToolchainURL)
            }
            if !customToolchainURL.isEmpty {
                return (LCOnDeviceToolchainAdapter(), customToolchainURL, nil)
            }
            return (LCRemoteBuilderAdapter(), nil, nil)
        case .auto:
            if toolchainAvailability.onDeviceFrameworkPresent && resolvedSDK != nil {
                return (LCOnDeviceToolchainAdapter(), nil, nil)
            }
            if !settings.remoteBuilderURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return (LCRemoteBuilderAdapter(), nil, nil)
            }
            return (LCOnDeviceToolchainAdapter(), nil, nil)
        }
    }

    private func installCompiledModuleDylib(
        dylibPath: String,
        priorResult: LCStudioBuildResult
    ) async -> LCStudioBuildResult {
        buildStatus = "Signing & installing module dylib…"
        let sourceURL = URL(fileURLWithPath: dylibPath)
        let prefs = LCBuilderGlobalPreferences.shared
        let rawFolder = prefs.defaultModuleFolder
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: "..", with: "")
        let targetFolderURL = rawFolder.isEmpty
            ? LCPath.modulePath
            : LCPath.modulePath.appendingPathComponent(rawFolder, isDirectory: true)
        let displayFolderPrefix = rawFolder.isEmpty ? "Modules/" : "Modules/\(rawFolder)/"

        var updatedDiagnostics = priorResult.diagnostics
        var updatedLog = priorResult.rawLog

        do {
            let installedURL: URL = try await lcRunOffMain {
                let fm = FileManager.default
                try fm.createDirectory(at: targetFolderURL, withIntermediateDirectories: true)
                let destURL = targetFolderURL.appendingPathComponent(sourceURL.lastPathComponent)
                if fm.fileExists(atPath: destURL.path) {
                    try fm.removeItem(at: destURL)
                }
                try fm.copyItem(at: sourceURL, to: destURL)
                return destURL
            }

            if !rawFolder.isEmpty, !DataManager.shared.model.moduleFolderNames.contains(rawFolder) {
                DataManager.shared.model.moduleFolderNames.append(rawFolder)
                DataManager.shared.model.moduleFolderNames.sort()
            }

            do {
                let patchWarnings = try await LCModuleInstallService.patchAndSignCopiedModules(
                    at: [installedURL],
                    in: targetFolderURL
                )
                for warning in patchWarnings {
                    updatedDiagnostics.append(LCStudioDiagnostic(severity: .warning, message: warning))
                }
                updatedLog += "\nInstalled & signed module dylib at \(displayFolderPrefix)\(installedURL.lastPathComponent)\n"
            } catch {
                let warnMsg = "Copied module to \(displayFolderPrefix)\(installedURL.lastPathComponent), but signing reported: \(error.localizedDescription)"
                updatedDiagnostics.append(LCStudioDiagnostic(severity: .warning, message: warnMsg))
                updatedLog += "\n\(warnMsg)\n"
            }

            let assignBundleID = prefs.defaultModuleAssignBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            if prefs.autoEnableBuiltModules && !assignBundleID.isEmpty {
                let allApps = DataManager.shared.model.apps + DataManager.shared.model.hiddenApps
                if let targetApp = allApps.first(where: { $0.bundleIdentifier == assignBundleID }) {
                    if !rawFolder.isEmpty {
                        targetApp.uiModuleFolder = rawFolder
                    }
                    if targetApp.uiDontLoadModuleLoader {
                        targetApp.uiDontLoadModuleLoader = false
                    }
                    updatedLog += "Assigned & enabled built module for \(targetApp.displayName) (\(assignBundleID)).\n"
                }
            }

            return LCStudioBuildResult(
                id: priorResult.id,
                projectId: priorResult.projectId,
                succeeded: true,
                durationSeconds: priorResult.durationSeconds,
                backendUsed: priorResult.backendUsed,
                sdkVersion: priorResult.sdkVersion,
                minimumIOSVersion: priorResult.minimumIOSVersion,
                diagnostics: updatedDiagnostics,
                rawLog: updatedLog,
                outputAppPath: priorResult.outputAppPath,
                outputDylibPath: installedURL.path,
                outputIPAPath: priorResult.outputIPAPath,
                installedBundleId: priorResult.installedBundleId,
                timestamp: priorResult.timestamp,
                phaseTimings: priorResult.phaseTimings,
                memoryBeforeBytes: priorResult.memoryBeforeBytes,
                memoryAfterBytes: priorResult.memoryAfterBytes,
                cachedObjectCount: priorResult.cachedObjectCount,
                compiledFileCount: priorResult.compiledFileCount,
                outputFrameworkPath: priorResult.outputFrameworkPath
            )
        } catch {
            let errMsg = "Failed to install module dylib into \(displayFolderPrefix): \(error.localizedDescription)"
            updatedDiagnostics.append(LCStudioDiagnostic(severity: .error, message: errMsg))
            updatedLog += "\n\(errMsg)\n"
            return LCStudioBuildResult(
                id: priorResult.id,
                projectId: priorResult.projectId,
                succeeded: false,
                durationSeconds: priorResult.durationSeconds,
                backendUsed: priorResult.backendUsed,
                sdkVersion: priorResult.sdkVersion,
                minimumIOSVersion: priorResult.minimumIOSVersion,
                diagnostics: updatedDiagnostics,
                rawLog: updatedLog,
                outputAppPath: priorResult.outputAppPath,
                outputDylibPath: priorResult.outputDylibPath,
                outputIPAPath: priorResult.outputIPAPath,
                installedBundleId: priorResult.installedBundleId,
                timestamp: priorResult.timestamp,
                phaseTimings: priorResult.phaseTimings,
                memoryBeforeBytes: priorResult.memoryBeforeBytes,
                memoryAfterBytes: priorResult.memoryAfterBytes,
                cachedObjectCount: priorResult.cachedObjectCount,
                compiledFileCount: priorResult.compiledFileCount,
                outputFrameworkPath: priorResult.outputFrameworkPath
            )
        }
    }

    private func installAndLaunchCompiledApp(
        appPath: String,
        project: LCStudioProjectInfo,
        launchMode: LCStudioLaunchMode,
        attachDebug: Bool,
        showFloatingOverlay: Bool,
        priorResult: LCStudioBuildResult
    ) async -> LCStudioBuildResult {
        buildStatus = "Installing \(project.name)…"
        let appURL = URL(fileURLWithPath: appPath, isDirectory: true)
        var updatedDiagnostics = priorResult.diagnostics
        var updatedLog = priorResult.rawLog

        do {
            let installedApp = try await LCAppInstaller.installCompiledAppBundle(
                at: appURL,
                replacingBundleId: project.bundleIdentifier
            ) { [weak self] _, phase in
                self?.buildStatus = phase
            }

            updatedLog += "\nInstalled \(installedApp.displayName) (\(installedApp.bundleIdentifier)) directly into LiveContainer.\n"

            switch launchMode {
            case .buildOnly, .installOnly, .runInLinux:
                break
            case .installAndStage:
                buildStatus = "Launching \(installedApp.displayName) in Stage…"
                let launchResult = await LCLiveRuntimeLauncher.launch(
                    app: installedApp,
                    mode: .stage,
                    attachDebug: attachDebug,
                    showFloatingAgentOverlay: showFloatingOverlay
                )
                if !launchResult.ok {
                    updatedDiagnostics.append(LCStudioDiagnostic(severity: .warning, message: launchResult.message))
                    updatedLog += "Stage launch warning: \(launchResult.message)\n"
                } else {
                    updatedLog += "Launched \(installedApp.displayName) in Stage (\(launchResult.modeUsed)).\n"
                }
            case .installAndMultitask:
                buildStatus = "Launching \(installedApp.displayName) in Multitask…"
                try await installedApp.runApp(multitask: true)
            case .installAndDebugStudio:
                buildStatus = "Opening \(installedApp.displayName) in Debug Studio…"
                DataManager.shared.model.activeDebugApp = installedApp
            }

            return LCStudioBuildResult(
                id: priorResult.id,
                projectId: priorResult.projectId,
                succeeded: true,
                durationSeconds: priorResult.durationSeconds,
                backendUsed: priorResult.backendUsed,
                sdkVersion: priorResult.sdkVersion,
                minimumIOSVersion: priorResult.minimumIOSVersion,
                diagnostics: updatedDiagnostics,
                rawLog: updatedLog,
                outputAppPath: priorResult.outputAppPath,
                outputDylibPath: priorResult.outputDylibPath,
                outputIPAPath: priorResult.outputIPAPath,
                installedBundleId: installedApp.bundleIdentifier,
                timestamp: priorResult.timestamp,
                phaseTimings: priorResult.phaseTimings,
                memoryBeforeBytes: priorResult.memoryBeforeBytes,
                memoryAfterBytes: priorResult.memoryAfterBytes,
                cachedObjectCount: priorResult.cachedObjectCount,
                compiledFileCount: priorResult.compiledFileCount,
                outputFrameworkPath: priorResult.outputFrameworkPath
            )
        } catch {
            let errMsg = "Install/launch failed: \(error.localizedDescription)"
            updatedDiagnostics.append(LCStudioDiagnostic(severity: .error, message: errMsg))
            updatedLog += "\n\(errMsg)\n"
            return LCStudioBuildResult(
                id: priorResult.id,
                projectId: priorResult.projectId,
                succeeded: false,
                durationSeconds: priorResult.durationSeconds,
                backendUsed: priorResult.backendUsed,
                sdkVersion: priorResult.sdkVersion,
                minimumIOSVersion: priorResult.minimumIOSVersion,
                diagnostics: updatedDiagnostics,
                rawLog: updatedLog,
                outputAppPath: priorResult.outputAppPath,
                outputDylibPath: priorResult.outputDylibPath,
                outputIPAPath: priorResult.outputIPAPath,
                installedBundleId: nil,
                timestamp: priorResult.timestamp,
                phaseTimings: priorResult.phaseTimings,
                memoryBeforeBytes: priorResult.memoryBeforeBytes,
                memoryAfterBytes: priorResult.memoryAfterBytes,
                cachedObjectCount: priorResult.cachedObjectCount,
                compiledFileCount: priorResult.compiledFileCount,
                outputFrameworkPath: priorResult.outputFrameworkPath
            )
        }
    }

    // MARK: - Standalone IPA Export

    func exportIPA(projectId: String) async throws -> URL {
        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            throw LCStudioBuildError.projectNotFound(projectId)
        }

        let settings = loadSettings(for: projectId)
        guard settings.targetType == .app else {
            throw LCStudioBuildError.packagingFailed(
                "Standalone IPA export is only available for iOS App targets (current target: \(settings.targetType.displayName)). Switch Target Type to iOS App in Builder → Settings."
            )
        }

        let projectDir = LCStudioProjectStore.projectDirectory(id: projectId)

        var appBundleURL = locateBuiltAppBundle(projectId: projectId, projectDir: projectDir)
        if let existingAppURL = appBundleURL {
            let isFresh: Bool = (try? await lcRunOffMain {
                Self.isBuiltAppBundleUpToDate(existingAppURL, in: projectDir)
            }) ?? false
            if !isFresh {
                appBundleURL = nil
            }
        }

        if appBundleURL == nil {
            let buildResult = await build(projectId: projectId, launchMode: .buildOnly)
            guard buildResult.succeeded else {
                let firstErr = buildResult.diagnostics.first(where: { $0.severity == .error })?.message
                throw LCStudioBuildError.noBuildArtifact(firstErr ?? buildResult.summaryText)
            }
            if let builtPath = buildResult.outputAppPath {
                appBundleURL = URL(fileURLWithPath: builtPath, isDirectory: true)
            } else {
                appBundleURL = locateBuiltAppBundle(projectId: projectId, projectDir: projectDir)
            }
        }

        guard let resolvedAppURL = appBundleURL else {
            throw LCStudioBuildError.noBuildArtifact("Build produced no .app bundle (target type: \(settings.targetType.displayName)).")
        }

        // Reload settings in case the fresh build incremented `buildNumber`.
        let finalSettings = loadSettings(for: projectId)
        let ipaURL: URL = try await lcRunOffMain {
            try LCStudioIPAExporter.exportStandaloneIPA(
                appBundleURL: resolvedAppURL,
                project: project,
                settings: finalSettings
            )
        }

        if let prior = lastBuildByProject[projectId] {
            lastBuildByProject[projectId] = LCStudioBuildResult(
                id: prior.id,
                projectId: prior.projectId,
                succeeded: prior.succeeded,
                durationSeconds: prior.durationSeconds,
                backendUsed: prior.backendUsed,
                sdkVersion: prior.sdkVersion,
                minimumIOSVersion: prior.minimumIOSVersion,
                diagnostics: prior.diagnostics,
                rawLog: prior.rawLog,
                outputAppPath: prior.outputAppPath,
                outputDylibPath: prior.outputDylibPath,
                outputIPAPath: ipaURL.path,
                installedBundleId: prior.installedBundleId,
                timestamp: prior.timestamp,
                phaseTimings: prior.phaseTimings,
                memoryBeforeBytes: prior.memoryBeforeBytes,
                memoryAfterBytes: prior.memoryAfterBytes,
                cachedObjectCount: prior.cachedObjectCount,
                compiledFileCount: prior.compiledFileCount,
                outputFrameworkPath: prior.outputFrameworkPath
            )
        }

        return ipaURL
    }

    private func locateBuiltAppBundle(projectId: String, projectDir: URL) -> URL? {
        let fm = FileManager.default
        if let lastPath = lastBuildByProject[projectId]?.outputAppPath {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: lastPath, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: lastPath, isDirectory: true)
            }
        }
        let buildDir = projectDir.appendingPathComponent(".build", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(
            at: buildDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        return items.first { url in
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return vals?.isDirectory == true
                && vals?.isSymbolicLink != true
                && url.lastPathComponent.hasSuffix(".app")
        }
    }

    private nonisolated static func isBuiltAppBundleUpToDate(_ appBundleURL: URL, in projectDir: URL) -> Bool {
        let fm = FileManager.default
        let targetURL = LCBoundedFileReader.resolveMachOExecutableURL(for: appBundleURL) ?? appBundleURL
        guard let appDate = (try? targetURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? (try? appBundleURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) else {
            return false
        }

        guard let enumerator = fm.enumerator(
            at: projectDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsPackageDescendants]
        ) else {
            return false
        }

        for case let itemURL as URL in enumerator {
            let name = itemURL.lastPathComponent
            let vals = try? itemURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])
            if vals?.isSymbolicLink == true {
                if vals?.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            if vals?.isDirectory == true {
                if name == ".build" || name == "agent" || name == ".git" || name == "__MACOSX" {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard vals?.isRegularFile == true, name != ".DS_Store" else { continue }
            if let modDate = vals?.contentModificationDate, modDate > appDate {
                return false
            }
        }

        return true
    }

    // MARK: - LCAgentBuildBridge Conformance

    func buildProject(projectId: String, configuration: String) async throws -> String {
        let normalizedConfig = configuration.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let optOverride = normalizedConfig.contains("release") ? "release" : "debug"
        let result = await performBuild(
            projectId: projectId,
            launchMode: .buildOnly,
            optimizationOverride: optOverride
        )

        var lines: [String] = [
            result.summaryText,
            "Backend: \(result.backendUsed) | SDK: iOS \(result.sdkVersion) (min iOS \(result.minimumIOSVersion))",
        ]
        if let appPath = result.outputAppPath {
            lines.append("App Bundle: \(appPath)")
        }
        if let dylibPath = result.outputDylibPath {
            lines.append("Module Dylib: \(dylibPath)")
        }
        if !result.diagnostics.isEmpty {
            lines.append("Diagnostics (\(result.errorCount) error(s), \(result.warningCount) warning(s)):")
            for diag in result.diagnostics.prefix(30) {
                let loc = diag.locationText.map { "\($0): " } ?? ""
                lines.append("  [\(diag.severity.rawValue)] \(loc)\(diag.message)")
            }
            if result.diagnostics.count > 30 {
                lines.append("  … and \(result.diagnostics.count - 30) more diagnostic(s).")
            }
        }
        return lines.joined(separator: "\n")
    }

    @_disfavoredOverload
    func exportIPA(projectId: String) async throws -> String {
        let ipaURL: URL = try await exportIPA(projectId: projectId)
        return "Exported standalone IPA (verified pristine MH_EXECUTE) to \(ipaURL.path)"
    }

    // MARK: - Unified Artifact Export (.ipa / .dylib / .framework / .deb / Project ZIP)

    func exportArtifact(
        projectId: String,
        artifact: LCStudioExportArtifact
    ) async throws -> URL {
        switch artifact {
        case .ipa:
            return try await exportIPA(projectId: projectId)
        case .projectZip:
            return try await exportProjectZip(projectId: projectId)
        case .framework:
            return try await exportFrameworkArtifact(projectId: projectId)
        case .dylib:
            return try await exportDylibArtifact(projectId: projectId)
        case .deb:
            return try await exportDebArtifact(projectId: projectId, rootless: true)
        case .debRootful:
            return try await exportDebArtifact(projectId: projectId, rootless: false)
        }
    }

    func exportArtifact(
        projectId: String,
        artifact: String
    ) async throws -> URL {
        let normalized = artifact.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let kind: LCStudioExportArtifact
        switch normalized {
        case "ipa": kind = .ipa
        case "dylib", "module", "module_dylib": kind = .dylib
        case "framework", "framework_zip": kind = .framework
        case "deb", "deb_rootless", "rootless_deb": kind = .deb
        case "deb_rootful", "rootful_deb": kind = .debRootful
        case "project_zip", "project", "zip": kind = .projectZip
        default:
            throw LCStudioBuildError.packagingFailed("Unsupported export artifact kind '\(artifact)'.")
        }
        return try await exportArtifact(projectId: projectId, artifact: kind)
    }

    private func exportFrameworkArtifact(projectId: String) async throws -> URL {
        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            throw LCStudioBuildError.projectNotFound(projectId)
        }
        let projectDir = LCStudioProjectStore.projectDirectory(id: projectId)
        var frameworkURL = locateBuiltFrameworkBundle(projectId: projectId, projectDir: projectDir)
        if frameworkURL == nil {
            let buildResult = await build(projectId: projectId, launchMode: .buildOnly)
            guard buildResult.succeeded else {
                let firstErr = buildResult.diagnostics.first(where: { $0.severity == .error })?.message
                throw LCStudioBuildError.noBuildArtifact(firstErr ?? buildResult.summaryText)
            }
            if let builtPath = buildResult.outputFrameworkPath {
                frameworkURL = URL(fileURLWithPath: builtPath, isDirectory: true)
            } else {
                frameworkURL = locateBuiltFrameworkBundle(projectId: projectId, projectDir: projectDir)
            }
        }
        guard let resolvedFW = frameworkURL else {
            throw LCStudioBuildError.noBuildArtifact("No compiled .framework bundle found. Switch Target Type to Dynamic Framework (.framework) and rebuild.")
        }
        let finalSettings = loadSettings(for: projectId)
        return try await lcRunOffMain {
            try LCStudioArtifactPackager.exportFrameworkZip(
                frameworkURL: resolvedFW,
                project: project,
                settings: finalSettings
            )
        }
    }

    private func exportDylibArtifact(projectId: String) async throws -> URL {
        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            throw LCStudioBuildError.projectNotFound(projectId)
        }
        let dylibURL = try await resolveOrBuildDylib(projectId: projectId)
        let settings = loadSettings(for: projectId)
        return try await lcRunOffMain {
            let fm = FileManager.default
            let safeName = LCStudioBundlePackager.sanitizeExportComponent(project.name, fallback: "StudioModule")
            let safeVer = LCStudioBundlePackager.sanitizeExportComponent(settings.marketingVersion, fallback: "1.0")
            let destURL = try lcExportArtifactFileURL(fileName: "\(safeName)-v\(safeVer).dylib", fileManager: fm)
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }
            try fm.copyItem(at: dylibURL, to: destURL)
            return destURL
        }
    }

    private func exportDebArtifact(projectId: String, rootless: Bool) async throws -> URL {
        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            throw LCStudioBuildError.projectNotFound(projectId)
        }
        let dylibURL = try await resolveOrBuildDylib(projectId: projectId)
        let settings = loadSettings(for: projectId)
        let assignBundleID = LCBuilderGlobalPreferences.shared.defaultModuleAssignBundleID
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let filterBundles = assignBundleID.isEmpty ? [] : [assignBundleID]
        return try await lcRunOffMain {
            try LCStudioArtifactPackager.exportDebPackage(
                dylibURL: dylibURL,
                project: project,
                settings: settings,
                rootless: rootless,
                filterBundleIdentifiers: filterBundles
            )
        }
    }

    private func resolveOrBuildDylib(projectId: String) async throws -> URL {
        let projectDir = LCStudioProjectStore.projectDirectory(id: projectId)
        if let existing = locateBuiltDylib(projectId: projectId, projectDir: projectDir) {
            return existing
        }
        let buildResult = await build(projectId: projectId, launchMode: .buildOnly)
        guard buildResult.succeeded else {
            let firstErr = buildResult.diagnostics.first(where: { $0.severity == .error })?.message
            throw LCStudioBuildError.noBuildArtifact(firstErr ?? buildResult.summaryText)
        }
        if let path = buildResult.outputDylibPath, FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let found = locateBuiltDylib(projectId: projectId, projectDir: projectDir) {
            return found
        }
        throw LCStudioBuildError.noBuildArtifact("No compiled .dylib found. Switch Target Type to LiveContainer Module (.dylib) and rebuild.")
    }

    private func locateBuiltDylib(projectId: String, projectDir: URL) -> URL? {
        let fm = FileManager.default
        if let lastPath = lastBuildByProject[projectId]?.outputDylibPath,
           fm.fileExists(atPath: lastPath) {
            return URL(fileURLWithPath: lastPath)
        }
        let buildDir = projectDir.appendingPathComponent(".build", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(at: buildDir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
            return nil
        }
        return items.first { $0.pathExtension.lowercased() == "dylib" && !$0.lastPathComponent.hasSuffix(".framework.dylib") }
    }

    private func locateBuiltFrameworkBundle(projectId: String, projectDir: URL) -> URL? {
        let fm = FileManager.default
        if let lastPath = lastBuildByProject[projectId]?.outputFrameworkPath {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: lastPath, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: lastPath, isDirectory: true)
            }
        }
        let buildDir = projectDir.appendingPathComponent(".build", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(
            at: buildDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        return items.first { url in
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return vals?.isDirectory == true && vals?.isSymbolicLink != true && url.lastPathComponent.hasSuffix(".framework")
        }
    }

    // MARK: - Cache & Memory Inspection + Scoped Cleanup

    func inspectCacheStatus(projectId: String? = nil) async -> LCStudioCacheReport {
        let installedSDKs = LCSDKManager.shared.installedSDKs
        let sdkPairs: [(version: String, sdkPath: String, cachePath: String)] = installedSDKs.map { sdk in
            (sdk.version, sdk.rootPath, LCSDKManager.shared.moduleCacheURL(for: sdk.version).path)
        }
        let toolchainPath = toolchainAvailability.onDevicePath

        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            var sdksTotal: Int64 = 0
            var perSDK: [(version: String, sdkBytes: Int64, cacheBytes: Int64)] = []
            for entry in sdkPairs {
                let sdkSize = Self.directorySize(at: URL(fileURLWithPath: entry.sdkPath), fileManager: fm)
                let cacheSize = Self.directorySize(at: URL(fileURLWithPath: entry.cachePath), fileManager: fm)
                sdksTotal += sdkSize
                perSDK.append((version: entry.version, sdkBytes: sdkSize, cacheBytes: cacheSize))
            }

            let moduleCacheTotal = Self.directorySize(at: LCPath.studioModuleCachePath, fileManager: fm)

            var projectBuildsTotal: Int64 = 0
            var selectedProjectBuild: Int64? = nil
            var perProject: [(projectId: String, name: String, bytes: Int64)] = []
            for proj in LCStudioProjectStore.listProjects() {
                let buildDir = LCStudioProjectStore.projectDirectory(id: proj.id).appendingPathComponent(".build", isDirectory: true)
                let bytes = Self.directorySize(at: buildDir, fileManager: fm)
                projectBuildsTotal += bytes
                if proj.id == projectId {
                    selectedProjectBuild = bytes
                }
                if bytes > 0 {
                    perProject.append((projectId: proj.id, name: proj.name, bytes: bytes))
                }
            }
            perProject.sort { $0.bytes > $1.bytes }

            let exportsTotal = Self.directorySize(at: lcExportArtifactDirectoryURL(fileManager: fm), fileManager: fm)

            let toolchainTotal: Int64
            if let toolchainPath {
                let binURL = URL(fileURLWithPath: toolchainPath)
                let parent = binURL.deletingLastPathComponent()
                if parent.pathExtension.lowercased() == "framework" {
                    toolchainTotal = Self.directorySize(at: parent, fileManager: fm)
                } else {
                    let attrs = try? fm.attributesOfItem(atPath: binURL.path)
                    toolchainTotal = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                }
            } else {
                toolchainTotal = 0
            }

            return LCStudioCacheReport(
                sdksTotalBytes: sdksTotal,
                moduleCacheBytes: moduleCacheTotal,
                projectBuildsBytes: projectBuildsTotal,
                selectedProjectBuildBytes: selectedProjectBuild,
                exportsBytes: exportsTotal,
                toolchainBytes: toolchainTotal,
                availableMemoryBytes: LCBuilderGlobalPreferences.availableMemoryBytes(),
                physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
                currentFootprintBytes: LCBuilderGlobalPreferences.currentFootprintBytes(),
                perSDKBytes: perSDK,
                perProjectBuildBytes: perProject
            )
        }.value
    }

    func cleanCaches(
        scope: LCStudioCacheScope,
        projectId: String? = nil,
        sdkVersion: String? = nil
    ) async throws -> Int64 {
        if isBuilding && (scope == .projectBuild || scope == .allProjectBuilds || scope == .moduleCache || scope == .all) {
            throw LCStudioBuildError.buildAlreadyInProgress
        }

        var freed: Int64 = 0

        if scope == .moduleCache || scope == .all {
            freed += try await LCSDKManager.shared.clearModuleCache(for: scope == .all ? nil : sdkVersion)
        }

        let remainingFreed: Int64 = try await lcRunOffMain {
            let fm = FileManager.default
            var localFreed: Int64 = 0

            if scope == .projectBuild, let projectId, !projectId.isEmpty {
                let buildDir = LCStudioProjectStore.projectDirectory(id: projectId).appendingPathComponent(".build", isDirectory: true)
                localFreed += Self.removeDirectoryMeasuringBytes(at: buildDir, fileManager: fm)
            }

            if scope == .allProjectBuilds || scope == .all {
                for proj in LCStudioProjectStore.listProjects() {
                    let buildDir = LCStudioProjectStore.projectDirectory(id: proj.id).appendingPathComponent(".build", isDirectory: true)
                    localFreed += Self.removeDirectoryMeasuringBytes(at: buildDir, fileManager: fm)
                }
            }

            if scope == .exports || scope == .all {
                let exportsDir = lcExportArtifactDirectoryURL(fileManager: fm)
                if let items = try? fm.contentsOfDirectory(at: exportsDir, includingPropertiesForKeys: nil) {
                    for item in items {
                        localFreed += Self.removeDirectoryMeasuringBytes(at: item, fileManager: fm)
                    }
                }
            }

            if scope == .toolchainTemp || scope == .all {
                let tmpDir = fm.temporaryDirectory
                let prefixes = ["LCSDKImport-", "LCSDKDownload-", "LCSDKRange-", "LCRemoteApp-", "LCRemoteFW-", "LCProjectImport-", "LCProjectExport-", "lc_studio_"]
                if let items = try? fm.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil) {
                    for item in items where prefixes.contains(where: { item.lastPathComponent.hasPrefix($0) }) {
                        localFreed += Self.removeDirectoryMeasuringBytes(at: item, fileManager: fm)
                    }
                }
            }

            return localFreed
        }

        return freed + remainingFreed
    }

    private nonisolated static func directorySize(at url: URL, fileManager fm: FileManager) -> Int64 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: []) else {
            return 0
        }
        var total: Int64 = 0
        for case let item as URL in enumerator {
            guard let vals = try? item.resourceValues(forKeys: keys),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true,
                  let size = vals.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    private nonisolated static func removeDirectoryMeasuringBytes(at url: URL, fileManager fm: FileManager) -> Int64 {
        guard fm.fileExists(atPath: url.path) else { return 0 }
        let bytes = directorySize(at: url, fileManager: fm)
        do {
            try fm.removeItem(at: url)
            return bytes
        } catch {
            return 0
        }
    }

    // MARK: - Project ZIP Export & Import

    func exportProjectZip(projectId: String) async throws -> URL {
        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            throw LCStudioBuildError.projectNotFound(projectId)
        }
        let projectDir = LCStudioProjectStore.projectDirectory(id: projectId)
        let scrubbedSettings: LCStudioBuildSettings = {
            var copy = loadSettings(for: projectId)
            copy.remoteBuilderToken = ""
            return copy
        }()

        return try await lcRunOffMain {
            let fm = FileManager.default
            guard fm.fileExists(atPath: projectDir.path) else {
                throw LCStudioBuildError.projectNotFound(projectId)
            }
            let safeName = LCStudioBundlePackager.sanitizeExportComponent(project.name, fallback: "StudioProject")
            let destURL = try lcExportArtifactFileURL(fileName: "\(safeName)-Project.zip", fileManager: fm)
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }

            let tempExportDir = fm.temporaryDirectory.appendingPathComponent("LCProjectExport-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: tempExportDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tempExportDir) }

            let scrubbedSettingsURL = tempExportDir.appendingPathComponent("build-settings.json")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(scrubbedSettings).write(to: scrubbedSettingsURL, options: .atomic)

            let mappings: [[String: Any]] = [
                [
                    "sourcePath": projectDir.path,
                    "archivePrefix": safeName,
                    "skipSymlinks": true,
                    "excludedNames": [
                        ".build", ".git", ".DS_Store", "__MACOSX", "build-settings.json",
                        ".venv", "node_modules", ".next", "__pycache__", ".vite", "dist"
                    ],
                ],
                [
                    "sourcePath": scrubbedSettingsURL.path,
                    "archivePrefix": "\(safeName)/build-settings.json",
                    "skipSymlinks": true,
                ],
            ]
            if let archiveError = LCCreateZipArchive(destURL.path, mappings) {
                try? fm.removeItem(at: destURL)
                throw LCStudioBuildError.packagingFailed(archiveError)
            }
            guard fm.fileExists(atPath: destURL.path) else {
                throw LCStudioBuildError.packagingFailed("Project ZIP archive was not created.")
            }
            return destURL
        }
    }

    func importProjectZip(from zipURL: URL) async throws -> LCStudioProjectInfo {
        let importedProject: LCStudioProjectInfo = try await lcRunOffMain {
            let didAccess = zipURL.startAccessingSecurityScopedResource()
            defer {
                if didAccess {
                    zipURL.stopAccessingSecurityScopedResource()
                }
            }

            let fm = FileManager.default
            guard fm.fileExists(atPath: zipURL.path) else {
                throw LCStudioBuildError.importFailed("Selected ZIP file does not exist.")
            }

            let tempRoot = fm.temporaryDirectory.appendingPathComponent("LCProjectImport-\(UUID().uuidString)", isDirectory: true)
            let extractDir = tempRoot.appendingPathComponent("extracted", isDirectory: true)
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tempRoot) }

            if let extractError = LCExtractArchiveAtPath(
                zipURL.path,
                extractDir.path,
                [.skipUnsafeLinks, .normalizePermissions],
                nil
            ) {
                throw LCStudioBuildError.importFailed("Failed to extract ZIP archive: \(extractError)")
            }

            let sourceRoot = Self.unwrapSingleWrapperDirectory(at: extractDir, fileManager: fm)

            // Inspect optional project.json inside archive for metadata defaults.
            let importedManifestURL = sourceRoot.appendingPathComponent("project.json")
            let importedMeta = Self.decodeProjectInfo(at: importedManifestURL)

            let fallbackName: String = {
                let candidate = (sourceRoot == extractDir)
                    ? zipURL.deletingPathExtension().lastPathComponent
                    : sourceRoot.lastPathComponent
                let cleaned = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                return cleaned.isEmpty ? "Imported Studio App" : cleaned
            }()

            let projectName = importedMeta?.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? importedMeta!.name
                : fallbackName
            let bundleId = importedMeta?.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? importedMeta!.bundleIdentifier
                : nil

            var newProject = try LCStudioProjectStore.createProject(
                name: projectName,
                bundleIdentifier: bundleId
            )
            let destProjectDir = LCStudioProjectStore.projectDirectory(id: newProject.id)

            do {
                try Self.populateImportedProject(
                    from: sourceRoot,
                    into: destProjectDir,
                    fileManager: fm
                )
            } catch {
                try? LCStudioProjectStore.deleteProject(id: newProject.id)
                throw error
            }

            if let importedMeta {
                if !importedMeta.sdkVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    newProject.sdkVersion = importedMeta.sdkVersion
                }
                if !importedMeta.minimumIOSVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    newProject.minimumIOSVersion = importedMeta.minimumIOSVersion
                }
                newProject.updatedAt = Date()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                if let manifestData = try? encoder.encode(newProject) {
                    try? manifestData.write(to: destProjectDir.appendingPathComponent("project.json"), options: .atomic)
                }
            }

            return newProject
        }

        LCAgentSessionManager.shared.reloadAll()
        LCAgentSessionManager.shared.selectProject(id: importedProject.id)
        return importedProject
    }

    // MARK: - GitHub Repository Zipball Import

    func importProjectFromGitHub(
        repoURLString: String,
        branch: String? = "main",
        token: String? = nil
    ) async throws -> LCStudioProjectInfo {
        let parsed = try Self.parseGitHubRepository(repoURLString, defaultBranch: branch ?? "main")
        let trimmedToken = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let branchesToTry: [String]
        if parsed.branchExplicit || parsed.branch != "main" {
            branchesToTry = [parsed.branch]
        } else {
            branchesToTry = ["main", "master"]
        }

        var lastError: Error = LCStudioBuildError.importFailed("Unable to download repository archive.")

        for candidateBranch in branchesToTry {
            let encodedBranch = candidateBranch.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? candidateBranch
            let urlString: String
            if !trimmedToken.isEmpty {
                urlString = "https://api.github.com/repos/\(parsed.owner)/\(parsed.repo)/zipball/\(encodedBranch)"
            } else {
                urlString = "https://codeload.github.com/\(parsed.owner)/\(parsed.repo)/zip/refs/heads/\(encodedBranch)"
            }

            let validatedURL = try LCAgentEndpointValidator.validate(urlString)
            var request = URLRequest(url: validatedURL)
            request.httpMethod = "GET"
            request.timeoutInterval = 120
            request.setValue("LiveContainer-Studio", forHTTPHeaderField: "User-Agent")
            if !trimmedToken.isEmpty {
                request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            }

            do {
                let (downloadedTempURL, response) = try await URLSession.shared.download(for: request)
                defer { try? FileManager.default.removeItem(at: downloadedTempURL) }

                guard let http = response as? HTTPURLResponse else {
                    throw LCStudioBuildError.importFailed("GitHub returned a non-HTTP response.")
                }
                if http.statusCode == 404 && candidateBranch != branchesToTry.last {
                    continue
                }
                guard (200...299).contains(http.statusCode) else {
                    throw LCStudioBuildError.importFailed("GitHub download failed with HTTP \(http.statusCode) for \(parsed.owner)/\(parsed.repo)@\(candidateBranch).")
                }

                let fileAttrs = try? FileManager.default.attributesOfItem(atPath: downloadedTempURL.path)
                let fileSize = (fileAttrs?[.size] as? NSNumber)?.int64Value ?? 0
                let maxZipBytes: Int64 = 128 * 1024 * 1024
                guard fileSize > 0, fileSize <= maxZipBytes else {
                    throw LCStudioBuildError.importFailed("GitHub archive size (\(fileSize) bytes) is outside allowed bounds.")
                }

                let namedTempZip = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(parsed.repo)-\(UUID().uuidString.prefix(8)).zip")
                try FileManager.default.moveItem(at: downloadedTempURL, to: namedTempZip)
                defer { try? FileManager.default.removeItem(at: namedTempZip) }

                return try await importProjectZip(from: namedTempZip)
            } catch {
                lastError = error
            }
        }

        throw lastError
    }

    // MARK: - Private Import & Parsing Helpers

    private struct ParsedGitHubRepo: Sendable {
        let owner: String
        let repo: String
        let branch: String
        let branchExplicit: Bool
    }

    private nonisolated static func parseGitHubRepository(
        _ input: String,
        defaultBranch: String
    ) throws -> ParsedGitHubRepo {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LCStudioBuildError.invalidGitHubURL("Repository URL cannot be empty.")
        }

        let cleanDefaultBranch = defaultBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackBranch = cleanDefaultBranch.isEmpty ? "main" : cleanDefaultBranch

        let pathSegments: [String]
        if trimmed.contains("://") {
            guard let url = URL(string: trimmed),
                  let host = url.host?.lowercased(),
                  host == "github.com" || host == "www.github.com" else {
                throw LCStudioBuildError.invalidGitHubURL("Expected a github.com URL (e.g. https://github.com/owner/repo).")
            }
            pathSegments = url.path
                .split(separator: "/")
                .map(String.init)
                .filter { !$0.isEmpty }
        } else {
            let withoutHost = trimmed
                .replacingOccurrences(of: "github.com/", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            pathSegments = withoutHost
                .split(separator: "/")
                .map(String.init)
                .filter { !$0.isEmpty }
        }

        guard pathSegments.count >= 2 else {
            throw LCStudioBuildError.invalidGitHubURL("Could not parse owner/repo from '\(trimmed)'.")
        }

        let owner = pathSegments[0]
        var repo = pathSegments[1]
        if repo.hasSuffix(".git") {
            repo = String(repo.dropLast(4))
        }

        guard isValidGitHubToken(owner), isValidGitHubToken(repo) else {
            throw LCStudioBuildError.invalidGitHubURL("Invalid owner or repository name '\(owner)/\(repo)'.")
        }

        if pathSegments.count >= 4 && pathSegments[2] == "tree" {
            let urlBranch = pathSegments[3...].joined(separator: "/")
            if !urlBranch.isEmpty {
                return ParsedGitHubRepo(owner: owner, repo: repo, branch: urlBranch, branchExplicit: true)
            }
        }

        return ParsedGitHubRepo(
            owner: owner,
            repo: repo,
            branch: fallbackBranch,
            branchExplicit: fallbackBranch != "main"
        )
    }

    private nonisolated static func isValidGitHubToken(_ token: String) -> Bool {
        guard !token.isEmpty, token != ".", token != "..", !token.contains("..") else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        return token.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private nonisolated static func unwrapSingleWrapperDirectory(at extractDir: URL, fileManager fm: FileManager) -> URL {
        guard let topItems = try? fm.contentsOfDirectory(
            at: extractDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return extractDir
        }

        let meaningful = topItems.filter { item in
            let name = item.lastPathComponent
            return name != "__MACOSX" && name != ".DS_Store"
        }

        if meaningful.count == 1,
           let only = meaningful.first,
           let vals = try? only.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
           vals.isDirectory == true,
           vals.isSymbolicLink != true {
            return only
        }
        return extractDir
    }

    private nonisolated static func decodeProjectInfo(at url: URL) -> LCStudioProjectInfo? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        if let info = try? isoDecoder.decode(LCStudioProjectInfo.self, from: data) {
            return info
        }
        return try? JSONDecoder().decode(LCStudioProjectInfo.self, from: data)
    }

    private nonisolated static func populateImportedProject(
        from sourceRoot: URL,
        into destProjectDir: URL,
        fileManager fm: FileManager
    ) throws {
        let canonicalSource = sourceRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let sourcePrefix = canonicalSource.hasSuffix("/") ? canonicalSource : canonicalSource + "/"

        let topItems = try fm.contentsOfDirectory(
            at: sourceRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        )

        let hasImportedSwiftFiles: Bool = {
            guard let enumerator = fm.enumerator(
                at: sourceRoot,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsPackageDescendants]
            ) else { return false }
            for case let fileURL as URL in enumerator {
                let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if vals?.isSymbolicLink != true && vals?.isRegularFile == true && fileURL.pathExtension.lowercased() == "swift" {
                    return true
                }
            }
            return false
        }()

        // Replace starter scaffold sources/tests if the imported archive brings its own Swift files.
        if hasImportedSwiftFiles {
            let starterSources = destProjectDir.appendingPathComponent("Sources", isDirectory: true)
            let starterTests = destProjectDir.appendingPathComponent("Tests", isDirectory: true)
            try? fm.removeItem(at: starterSources)
            try? fm.removeItem(at: starterTests)
            try fm.createDirectory(at: starterSources, withIntermediateDirectories: true)
            try fm.createDirectory(at: starterTests, withIntermediateDirectories: true)
        }

        let hasSourcesFolder = topItems.contains { item in
            let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return item.lastPathComponent == "Sources" && vals?.isDirectory == true && vals?.isSymbolicLink != true
        }

        let skipNames: Set<String> = [
            ".build", ".git", "__MACOSX", ".DS_Store", "project.json",
            ".venv", "node_modules", ".next", "__pycache__", ".vite", "dist"
        ]

        for item in topItems {
            let name = item.lastPathComponent
            if skipNames.contains(name) { continue }

            let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if vals?.isSymbolicLink == true { continue }

            let resolvedItem = item.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedItem.hasPrefix(sourcePrefix) else { continue }

            let destURL: URL
            if !hasSourcesFolder && vals?.isDirectory != true && item.pathExtension.lowercased() == "swift" {
                destURL = destProjectDir.appendingPathComponent("Sources", isDirectory: true).appendingPathComponent(name)
            } else {
                destURL = destProjectDir.appendingPathComponent(name, isDirectory: vals?.isDirectory == true)
            }

            if vals?.isDirectory == true {
                try copyDirectoryWithoutSymlinks(from: item, to: destURL, sourcePrefix: sourcePrefix, fileManager: fm)
            } else {
                try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: destURL.path) {
                    try fm.removeItem(at: destURL)
                }
                try fm.copyItem(at: item, to: destURL)
            }
        }
    }

    private nonisolated static func copyDirectoryWithoutSymlinks(
        from sourceDir: URL,
        to destDir: URL,
        sourcePrefix: String,
        fileManager fm: FileManager
    ) throws {
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let children = try fm.contentsOfDirectory(
            at: sourceDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        )
        let nestedSkipNames: Set<String> = [
            ".DS_Store", ".git", ".build", "__MACOSX",
            ".venv", "node_modules", ".next", "__pycache__", ".vite", "dist"
        ]
        for child in children {
            let name = child.lastPathComponent
            if nestedSkipNames.contains(name) {
                continue
            }
            let vals = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if vals?.isSymbolicLink == true { continue }

            let resolved = child.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolved.hasPrefix(sourcePrefix) else { continue }

            let target = destDir.appendingPathComponent(name, isDirectory: vals?.isDirectory == true)
            if vals?.isDirectory == true {
                try copyDirectoryWithoutSymlinks(from: child, to: target, sourcePrefix: sourcePrefix, fileManager: fm)
            } else {
                if fm.fileExists(atPath: target.path) {
                    try fm.removeItem(at: target)
                }
                try fm.copyItem(at: child, to: target)
            }
        }
    }

    private nonisolated static func normalizeRelativeFilterPath(_ path: String) -> String {
        var clean = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.hasPrefix("./") {
            clean = String(clean.dropFirst(2))
        }
        return clean
    }
}
