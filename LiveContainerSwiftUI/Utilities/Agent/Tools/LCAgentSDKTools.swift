//
//  LCAgentSDKTools.swift
//  LiveContainerSwiftUI
//
//  Dedicated AI Agent tool (`sdk_manage`) for full iOS SDK lifecycle control:
//  list installed SDKs & built-in catalog (+ optional Mac slice script),
//  download SDK archives over HTTPS with SHA-256 verification and live progress,
//  import local `.sdk.zip`/`.tar.xz`/`.sdk` folders, export installed SDKs,
//  set default SDK, delete SDKs, cancel active downloads/imports, and clear
//  per-SDK or global Clang/Swift module caches.
//

import Foundation

enum LCAgentSDKTools {
    private static let maxOutputBytes = 24 * 1024

    // MARK: - Tool Definition

    static let toolDefinition = LCAgentToolDefinition(
        name: "sdk_manage",
        description: "Manage LiveContainer Studio iOS SDKs: list installed SDKs/catalog/active progress (with optional Mac slice script), download an SDK archive over HTTPS (with optional SHA-256 check), import a local .sdk.zip/.tar.xz/.sdk folder, export an installed SDK archive, set default SDK, delete an SDK (confirm=true), cancel an active download/import, or clear Clang/Swift module caches (confirm=true).",
        inputSchema: schema(
            properties: [
                "action": enumProp(
                    [
                        "list",
                        "download",
                        "import_local",
                        "export",
                        "set_default",
                        "delete",
                        "cancel",
                        "clear_cache"
                    ],
                    "SDK management action to execute."
                ),
                "url": prop("string", "HTTPS download URL to an iOS SDK archive (.sdk.zip, .tar.xz, .tar.gz) for 'download'."),
                "sdk_version": prop("string", "iOS SDK version (for catalog 'download', 'export', 'set_default', 'delete', or optional scope for 'clear_cache')."),
                "sha256": prop("string", "Optional expected SHA-256 hex digest for 'download' integrity verification."),
                "path": prop("string", "Local sandbox path inside Documents/, StudioProjects/, AppGroup/, Modules/, or tmp/ to an SDK archive or .sdk folder for 'import_local'."),
                "include_script": prop("boolean", "When true on 'list', include the Mac Xcode SDK slice packaging script (default false)."),
                "confirm": prop("boolean", "Must be true for destructive actions 'delete' and 'clear_cache'.")
            ],
            required: ["action"]
        )
    )

    // MARK: - Execution Entry Point

    @MainActor
    static func execute(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action'.")
        }

        switch action {
        case "list":
            return executeList(args: args)
        case "download":
            return await executeDownload(args: args, progressHandler: progressHandler)
        case "import_local":
            return await executeImportLocal(args: args, progressHandler: progressHandler)
        case "export":
            return await executeExport(args: args, progressHandler: progressHandler)
        case "set_default":
            return executeSetDefault(args: args)
        case "delete":
            return await executeDelete(args: args)
        case "cancel":
            return executeCancel()
        case "clear_cache":
            return await executeClearCache(args: args)
        default:
            return errorOutcome("Unknown sdk_manage action '\(action)'. Allowed: list, download, import_local, export, set_default, delete, cancel, clear_cache.")
        }
    }

    // MARK: - Actions

    @MainActor
    private static func executeList(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let sdkManager = LCSDKManager.shared
        sdkManager.reloadSDKs()
        let installedVersions = Set(sdkManager.installedSDKs.map(\.version))
        let includeScript = args["include_script"]?.boolValue ?? false

        var lines: [String] = [
            "iOS SDK Manager:",
            "- default_sdk_version: \(sdkManager.defaultSDKVersion)",
            "- is_importing: \(sdkManager.isImporting)",
            "- is_download_paused: \(sdkManager.isDownloadPaused)"
        ]

        if sdkManager.isImporting || sdkManager.isDownloadPaused {
            let pct = Int((min(max(sdkManager.importProgress, 0), 1) * 100).rounded())
            let status = sdkManager.importStatus.trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append("- active_progress: \(pct)%\(status.isEmpty ? "" : " (\(status))")")
            if let activeURL = sdkManager.activeDownloadURL, !activeURL.isEmpty {
                lines.append("- active_download_url: \(LCAgentKeychain.scrubSecrets(from: activeURL))")
            }
        }

        lines.append("- installed_sdks (\(sdkManager.installedSDKs.count)):")
        if sdkManager.installedSDKs.isEmpty {
            lines.append("  (none installed)")
        } else {
            for sdk in sdkManager.installedSDKs {
                let marker = sdk.version == sdkManager.defaultSDKVersion ? " [DEFAULT]" : ""
                let range: String
                if let first = sdk.validDeploymentTargets.first, let last = sdk.validDeploymentTargets.last {
                    range = first == last ? "iOS \(first)" : "iOS \(first)-\(last)"
                } else {
                    range = "iOS"
                }
                lines.append("  - \(sdk.version) (\(sdk.displayName))\(marker) | \(range) | \(formatBytes(sdk.installedBytes)) | source=\(sdk.sourceKind) | tbd_arm64=\(sdk.tbdNormalizedForArm64) | swift_testing=\(sdk.hasSwiftTesting)")
            }
        }

        lines.append("- catalog (\(LCSDKCatalogEntry.builtInCatalog.count)):")
        for entry in LCSDKCatalogEntry.builtInCatalog {
            let status = installedVersions.contains(entry.version) ? "installed" : "not_installed"
            let urlSuffix = catalogDownloadURL(for: entry) != nil ? " | direct_download=yes" : ""
            lines.append("  - \(entry.version) (\(entry.xcodeVersionLabel), min iOS \(entry.minimumDeploymentTarget), dl ~\(entry.estimatedDownloadMB) MB / disk ~\(entry.installedSizeMB) MB, swift_testing=\(entry.supportsSwiftTesting))\(urlSuffix) [\(status)]")
        }

        if includeScript {
            lines.append("")
            lines.append("Mac Xcode SDK Slice Packaging Script:")
            lines.append("```sh")
            lines.append(sdkManager.macSliceScript)
            lines.append("```")
        }

        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func executeDownload(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let rawURL = trimmedArg(args, "url")
        let requestedVersion = trimmedArg(args, "sdk_version")
        var expectedSHA256: String? = {
            let s = trimmedArg(args, "sha256").lowercased()
            return s.isEmpty ? nil : s
        }()

        let resolvedURLString: String
        if !rawURL.isEmpty {
            resolvedURLString = rawURL
        } else if !requestedVersion.isEmpty {
            guard let catalogEntry = LCSDKCatalogEntry.builtInCatalog.first(where: { $0.version == requestedVersion }) else {
                let known = LCSDKCatalogEntry.builtInCatalog.map(\.version).joined(separator: ", ")
                return errorOutcome("SDK version '\(requestedVersion)' was not found in the built-in catalog (known: \(known)). Pass an explicit HTTPS 'url' instead.")
            }
            guard let entryURL = catalogDownloadURL(for: catalogEntry), !entryURL.isEmpty else {
                return errorOutcome("Catalog entry iOS \(catalogEntry.version) does not bundle a redistribution URL. Pass an explicit HTTPS 'url' to your own SDK archive, or call sdk_manage(action: 'list', include_script: true) to package from Xcode on a Mac and import via sdk_manage(action: 'import_local').")
            }
            resolvedURLString = entryURL
            if expectedSHA256 == nil {
                expectedSHA256 = catalogSHA256(for: catalogEntry)
            }
        } else {
            return errorOutcome("Provide an HTTPS 'url' or a catalog 'sdk_version' for sdk_manage(action: 'download').")
        }

        guard let validatedURL = validateHTTPSURL(resolvedURLString) else {
            let safe = LCAgentKeychain.scrubSecrets(from: resolvedURLString)
            return errorOutcome("Invalid SDK download URL '\(safe)'. Must be a valid https:// URL without embedded credentials.")
        }

        if let sha = expectedSHA256 {
            let hexChars = CharacterSet(charactersIn: "0123456789abcdef")
            guard sha.count == 64 && sha.unicodeScalars.allSatisfy({ hexChars.contains($0) }) else {
                return errorOutcome("Invalid 'sha256' value. Expected a 64-character hexadecimal SHA-256 digest.")
            }
        }

        let sdkManager = LCSDKManager.shared
        progressHandler?("Downloading SDK…", validatedURL.lastPathComponent)

        do {
            let installed = try await sdkManager.downloadSDK(
                from: validatedURL,
                expectedSHA256: expectedSHA256,
                progressHandler: { progress, status in
                    let pct = Int((min(max(progress, 0), 1) * 100).rounded())
                    let detail = status.isEmpty ? "\(pct)%" : "\(pct)% · \(status)"
                    progressHandler?("Downloading SDK…", detail)
                }
            )
            progressHandler?("SDK installed", installed.displayName)
            return scrubbedCappedOutcome(
                """
                Downloaded and installed \(installed.displayName):
                - version: \(installed.version)
                - platform: \(installed.platformName)
                - size: \(formatBytes(installed.installedBytes))
                - tbd_normalized_for_arm64: \(installed.tbdNormalizedForArm64)
                - swift_testing: \(installed.hasSwiftTesting)
                - default_sdk_version: \(sdkManager.defaultSDKVersion)
                """
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func executeImportLocal(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let rawPath = trimmedArg(args, "path")
        guard !rawPath.isEmpty else {
            return errorOutcome("Missing required parameter 'path' for import_local (.sdk.zip, .tar.xz, .tar.gz archive, or .sdk folder).")
        }

        let sourceURL: URL
        switch resolveAllowedLocalPath(rawPath) {
        case .success(let url): sourceURL = url
        case .failure(let err): return err
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDir) else {
            return errorOutcome("SDK archive or folder not found at '\(rawPath)'.")
        }

        let sdkManager = LCSDKManager.shared
        let progressTask: Task<Void, Never>?
        if let progressHandler {
            progressHandler("Importing SDK…", sourceURL.lastPathComponent)
            progressTask = Task { @MainActor in
                var lastDetail = ""
                while !Task.isCancelled {
                    if sdkManager.isImporting {
                        let pct = Int((min(max(sdkManager.importProgress, 0), 1) * 100).rounded())
                        let detail = "\(pct)% · \(sdkManager.importStatus)"
                        if detail != lastDetail {
                            lastDetail = detail
                            progressHandler("Importing SDK…", detail)
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        } else {
            progressTask = nil
        }
        defer { progressTask?.cancel() }

        do {
            let installed: LCInstalledSDK
            if isDir.boolValue {
                installed = try await sdkManager.importSDKFolder(from: sourceURL)
            } else {
                installed = try await sdkManager.importSDKArchive(from: sourceURL)
            }
            progressHandler?("SDK imported", installed.displayName)
            return scrubbedCappedOutcome(
                """
                Imported \(installed.displayName):
                - version: \(installed.version)
                - platform: \(installed.platformName)
                - size: \(formatBytes(installed.installedBytes))
                - tbd_normalized_for_arm64: \(installed.tbdNormalizedForArm64)
                - swift_testing: \(installed.hasSwiftTesting)
                - default_sdk_version: \(sdkManager.defaultSDKVersion)
                """
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func executeExport(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let version = trimmedArg(args, "sdk_version")
        guard !version.isEmpty else {
            return errorOutcome("Missing required parameter 'sdk_version' for export.")
        }

        let sdkManager = LCSDKManager.shared
        sdkManager.reloadSDKs()
        guard sdkManager.installedSDKs.contains(where: { $0.version == version }) else {
            let installed = sdkManager.installedSDKs.map(\.version).joined(separator: ", ")
            return errorOutcome("SDK '\(version)' is not installed. Installed SDKs: \(installed.isEmpty ? "(none)" : installed).")
        }

        progressHandler?("Exporting SDK…", "Packaging iOS \(version) SDK archive…")
        do {
            let exportedURL = try await sdkManager.exportSDK(version: version)
            let bytes = fileByteSize(at: exportedURL)
            progressHandler?("SDK exported", exportedURL.lastPathComponent)
            return scrubbedCappedOutcome(
                """
                Exported iOS \(version) SDK archive:
                - path: \(exportedURL.path)
                - file_name: \(exportedURL.lastPathComponent)
                - size: \(formatBytes(bytes)) (\(bytes) bytes)
                """
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func executeSetDefault(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let version = trimmedArg(args, "sdk_version")
        guard !version.isEmpty else {
            return errorOutcome("Missing required parameter 'sdk_version' for set_default.")
        }

        let sdkManager = LCSDKManager.shared
        sdkManager.reloadSDKs()
        guard sdkManager.installedSDKs.contains(where: { $0.version == version }) else {
            let installed = sdkManager.installedSDKs.map(\.version).joined(separator: ", ")
            return errorOutcome("SDK '\(version)' is not installed. Installed SDKs: \(installed.isEmpty ? "(none)" : installed).")
        }

        sdkManager.setDefaultSDK(version)
        return LCAgentToolExecutionOutcome(content: "Set default Studio iOS SDK to \(version).")
    }

    @MainActor
    private static func executeDelete(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("Action 'delete' is destructive and requires explicit confirm=true.")
        }

        let version = trimmedArg(args, "sdk_version")
        guard !version.isEmpty else {
            return errorOutcome("Missing required parameter 'sdk_version' for delete.")
        }

        let sdkManager = LCSDKManager.shared
        sdkManager.reloadSDKs()
        let affected = sdkManager.projectsUsingSDK(version: version).map(\.name)

        do {
            try await sdkManager.deleteSDK(version: version)
            var lines: [String] = [
                "Deleted iOS \(version) SDK and its module cache.",
                "- default_sdk_version: \(sdkManager.defaultSDKVersion)"
            ]
            if !affected.isEmpty {
                lines.append("- projects_previously_configured: \(affected.joined(separator: ", "))")
            }
            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func executeCancel() -> LCAgentToolExecutionOutcome {
        let sdkManager = LCSDKManager.shared
        guard sdkManager.isImporting || sdkManager.isDownloadPaused else {
            return LCAgentToolExecutionOutcome(content: "No SDK download or import is currently active.")
        }
        sdkManager.cancelImport()
        return LCAgentToolExecutionOutcome(content: "Requested cancellation of the active SDK download/import.")
    }

    @MainActor
    private static func executeClearCache(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("Action 'clear_cache' is destructive and requires explicit confirm=true.")
        }

        let versionArg = trimmedArg(args, "sdk_version")
        let version: String? = versionArg.isEmpty ? nil : versionArg

        do {
            let freed = try await LCSDKManager.shared.clearModuleCache(for: version)
            let scope = version.map { "iOS \($0) SDK" } ?? "all iOS SDKs"
            return LCAgentToolExecutionOutcome(
                content: "Cleared Studio module cache for \(scope) (freed \(formatBytes(freed)))."
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    // MARK: - Helpers

    private enum LocalPathResolution {
        case success(URL)
        case failure(LCAgentToolExecutionOutcome)
    }

    private static func catalogDownloadURL(for entry: LCSDKCatalogEntry) -> String? {
        let mirror = Mirror(reflecting: entry)
        for child in mirror.children {
            guard let label = child.label else { continue }
            if label == "downloadURL" || label == "archiveURL" || label == "mirrorURL" {
                if let str = child.value as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                } else if let url = child.value as? URL {
                    return url.absoluteString
                }
            }
        }
        return nil
    }

    private static func catalogSHA256(for entry: LCSDKCatalogEntry) -> String? {
        let mirror = Mirror(reflecting: entry)
        for child in mirror.children {
            guard let label = child.label else { continue }
            if label == "expectedSHA256" || label == "sha256" {
                if let str = child.value as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }
        return nil
    }

    private static func validateHTTPSURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host,
              !host.isEmpty,
              let url = components.url else {
            return nil
        }
        return url
    }

    private static func resolveAllowedLocalPath(_ rawPath: String) -> LocalPathResolution {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\\"), !trimmed.contains("\0") else {
            return .failure(errorOutcome("Invalid path '\(rawPath)'."))
        }

        let allowedRoots: [(prefix: String, url: URL)] = [
            ("documents/", LCPath.docPath),
            ("studioprojects/", LCPath.studioProjectsPath),
            ("appgroup/", LCPath.lcGroupDocPath),
            ("modules/", LCPath.modulePath),
            ("tmp/", FileManager.default.temporaryDirectory)
        ]

        let fm = FileManager.default

        if trimmed.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL
            for (_, root) in allowedRoots {
                let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
                let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
                if candidate.path.hasPrefix(rootPrefix) && candidate.path != canonicalRoot {
                    return .success(candidate)
                }
            }
            return .failure(errorOutcome("Blocked out-of-sandbox path '\(rawPath)'. Allowed roots: Documents/, StudioProjects/, AppGroup/, Modules/, and tmp/."))
        }

        let lowered = trimmed.lowercased()
        for (prefix, root) in allowedRoots {
            if lowered.hasPrefix(prefix) {
                let remainder = String(trimmed.dropFirst(prefix.count))
                do {
                    let resolved = try resolveSafeRelativePath(rootURL: root, relativePath: remainder)
                    return .success(resolved)
                } catch {
                    return .failure(errorOutcome(error.localizedDescription))
                }
            }
        }

        for (_, root) in allowedRoots {
            if let resolved = try? resolveSafeRelativePath(rootURL: root, relativePath: trimmed),
               fm.fileExists(atPath: resolved.path) {
                return .success(resolved)
            }
        }

        return .failure(errorOutcome("Could not find '\(rawPath)' inside Documents/, StudioProjects/, AppGroup/, Modules/, or tmp/."))
    }

    private static func resolveSafeRelativePath(rootURL: URL, relativePath: String) throws -> URL {
        let fm = FileManager.default
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw LCStudioProjectStoreError.fileNotFound(relativePath)
        }

        let canonicalRootURL = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let canonicalRootPath = canonicalRootURL.path
        let rootPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"

        var trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") && trimmed.count > 1 {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }

        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }
        for comp in components where comp.isEmpty || comp == "." || comp == ".." {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }

        var cursor = canonicalRootURL
        for comp in components {
            cursor.appendPathComponent(comp)
            if let values = try? cursor.resourceValues(forKeys: [.isSymbolicLinkKey]),
               values.isSymbolicLink == true {
                throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
            }
            if fm.fileExists(atPath: cursor.path) {
                let resolvedStep = cursor.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolvedStep.hasPrefix(rootPrefix) else {
                    throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
                }
            }
        }

        let finalURL = cursor.resolvingSymlinksInPath().standardizedFileURL
        guard finalURL.path.hasPrefix(rootPrefix), finalURL.path != canonicalRootPath else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }
        return finalURL
    }

    private static func trimmedArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func fileByteSize(at url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    private static func scrubbedCappedOutcome(
        _ text: String,
        maxBytes: Int = maxOutputBytes,
        isError: Bool = false
    ) -> LCAgentToolExecutionOutcome {
        let scrubbed = LCAgentKeychain.scrubSecrets(from: text)
        let capped = truncateUTF8Bytes(scrubbed, maxBytes: maxBytes)
        return LCAgentToolExecutionOutcome(content: capped, isError: isError)
    }

    private static func truncateUTF8Bytes(_ text: String, maxBytes: Int) -> String {
        let limit = max(64, maxBytes)
        guard text.utf8.count > limit else { return text }
        let suffix = "\n… [truncated to \(limit) bytes]"
        let budget = max(0, limit - suffix.utf8.count)
        var idx = text.startIndex
        var count = 0
        while idx < text.endIndex {
            let next = text.index(after: idx)
            let step = text[idx..<next].utf8.count
            if count + step > budget { break }
            count += step
            idx = next
        }
        return String(text[..<idx]) + suffix
    }

    private static func errorOutcome(_ message: String) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(content: message, isError: true)
    }

    private static func schema(
        properties: [String: LCJSONValue],
        required: [String]
    ) -> [String: LCJSONValue] {
        var dict: [String: LCJSONValue] = [
            "type": .string("object"),
            "properties": .object(properties)
        ]
        if !required.isEmpty {
            dict["required"] = .array(required.map { .string($0) })
        }
        return dict
    }

    private static func prop(_ type: String, _ description: String) -> LCJSONValue {
        .object([
            "type": .string(type),
            "description": .string(description)
        ])
    }

    private static func enumProp(_ values: [String], _ description: String) -> LCJSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(values.map { .string($0) }),
            "description": .string(description)
        ])
    }
}
