//
//  LCToolchainInstallPipeline.swift
//  LiveContainerSwiftUI
//
//  Streaming HTTPS download, SHA-256 verification, archive extraction,
//  flat-dylib framework synthesis, LZFSE compiler-rt decompression, and P12
//  Mach-O signing pipeline for LCToolchainManager.
//

import Compression
import Foundation

extension LCToolchainManager {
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
        let progressBox = LCResumableProgressBox()

        defer {
            isDownloading = false
            isDownloadPaused = false
            activeDownloadController = nil
            activeCancelHandler = nil
            try? FileManager.default.removeItem(at: workDir)
        }

        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

            let controller = LCResumableDownloadController(
                url: validatedURL,
                destinationURL: downloadedArchiveURL,
                fallbackExpectedBytes: 150 * 1024 * 1024,
                artifactLabel: "toolchain",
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

            let localArchiveURL: URL
            do {
                localArchiveURL = try await withTaskCancellationHandler {
                    try await controller.start()
                } onCancel: {
                    controller.cancel()
                }
            } catch let downloadError as LCResumableDownloadError {
                switch downloadError {
                case .saveFailed:
                    throw LCToolchainManagerError.extractionFailed(downloadError.localizedDescription)
                case .httpError, .networkError:
                    throw LCToolchainManagerError.networkError(downloadError.localizedDescription)
                }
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
                    try LCSharedFormatters.sha256Hex(ofFileAt: localArchiveURL)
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

        let progressBox = LCResumableProgressBox()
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

    // MARK: - Internal Installation Pipeline

    private func installFromArchiveOrDirectory(
        sourceURL: URL,
        progressBox: LCResumableProgressBox,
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

    nonisolated static func signToolchainMachOBinaries(in frameworkURL: URL) async throws {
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

    nonisolated static func decompressLZFSEFile(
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

    nonisolated static func fileStamp(for url: URL, fileManager fm: FileManager) -> String {
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(url.path)|\(size)|\(Int64(mtime))"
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
}
