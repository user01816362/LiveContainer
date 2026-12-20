//
//  LCOnDeviceToolchainAdapter+LiveTypecheck.swift
//  LiveContainerSwiftUI
//
//  Tier-2 zero-codegen live syntax and typecheck diagnostics using the
//  on-device `LCToolchain.framework` against an isolated shadow buffer.
//

import Darwin
import Foundation

extension LCOnDeviceToolchainAdapter {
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
}
