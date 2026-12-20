//
//  LCOnDeviceToolchainAdapter+Invocation.swift
//  LiveContainerSwiftUI
//
//  Compiler/linker argument builders, source & plugin discovery helpers,
//  and large-stack POSIX/C ABI invocation plumbing for `LCOnDeviceToolchainAdapter`.
//

import Darwin
import Foundation
import os

extension LCOnDeviceToolchainAdapter {
    static func buildClangArguments(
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

    static func buildFrontendArguments(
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

    static func buildLinkerArguments(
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

    static func resolveBridgingHeader(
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

    static func discoverMacroPluginConfig(toolchainDir: URL, fileManager fm: FileManager) -> MacroPluginConfig {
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

    static func collectProjectSources(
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

    static func invokeCapturingStdIO(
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
