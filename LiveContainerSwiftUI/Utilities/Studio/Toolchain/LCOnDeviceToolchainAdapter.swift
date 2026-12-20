//
//  LCOnDeviceToolchainAdapter.swift
//  LiveContainerSwiftUI
//
//  On-device dynamic `LCToolchain.framework` compiler and linker adapter
//  (`swift-frontend`, `clang`, `ld64.lld`).
//

import Darwin
import Foundation

// MARK: - On-Device Dynamic Toolchain Adapter

struct LCOnDeviceToolchainAdapter: LCStudioCompilerAdapter {
    let name = "On-Device Toolchain"

    typealias OTCToolEntry = @convention(c) (Int32, UnsafePointer<UnsafePointer<CChar>?>?) -> Int32
    typealias OTCToolEntryV3 = @convention(c) (Int32, UnsafePointer<UnsafePointer<CChar>?>?, UnsafePointer<CChar>?) -> Int32
    typealias OTCLinkCanRunAgainFn = @convention(c) () -> Int32
    typealias OTCABIVersionFn = @convention(c) () -> Int32

    enum OTCToolInvoker {
        case v2(OTCToolEntry)
        case v3(OTCToolEntryV3, stripLeadingToolName: Bool)
    }

    struct MacroPluginConfig: Sendable {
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

    static let executionQueue = DispatchQueue(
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

    struct CollectedSources: Sendable {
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
}
