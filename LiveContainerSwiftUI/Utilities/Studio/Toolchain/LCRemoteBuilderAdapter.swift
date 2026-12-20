//
//  LCRemoteBuilderAdapter.swift
//  LiveContainerSwiftUI
//
//  LAN/HTTPS Remote Mac Xcode Builder HTTP adapter, health checks,
//  source packaging, and remote artifact unpacking.
//

import Foundation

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
