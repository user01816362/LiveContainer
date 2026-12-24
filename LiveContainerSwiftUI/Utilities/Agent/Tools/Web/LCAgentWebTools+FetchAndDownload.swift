//
//  LCAgentWebTools+FetchAndDownload.swift
//  LiveContainerSwiftUI
//
//  HTTP(S) content fetching (`web_fetch`) and streaming sandboxed downloads
//  (`download_file`).
//

import Foundation

extension LCAgentWebTools {
    // MARK: - 1. web_fetch

    static func executeWebFetch(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let rawURL = trimmedArg(args, "url")
        guard !rawURL.isEmpty else {
            return errorOutcome("Missing required parameter 'url'.")
        }

        let validatedURL: URL
        do {
            validatedURL = try validateSafeExternalURL(rawURL)
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }

        if let blocked = await LCAgentNetworkTools.gateLocalURL(validatedURL, tool: "web_fetch") {
            return blocked
        }

        let methodRaw = trimmedArg(args, "method").uppercased()
        let method = methodRaw.isEmpty ? "GET" : methodRaw
        guard method == "GET" || method == "HEAD" else {
            return errorOutcome("Invalid method '\(methodRaw)'. Allowed values: 'GET', 'HEAD'.")
        }

        let maxChars = min(max(500, args["max_chars"]?.intValue ?? defaultWebFetchMaxChars), maxWebFetchChars)
        let acceptHeader = sanitizeHeaderValue(trimmedArg(args, "accept"))

        var request = URLRequest(url: validatedURL)
        request.httpMethod = method
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(agentUserAgent, forHTTPHeaderField: "User-Agent")
        if !acceptHeader.isEmpty {
            request.setValue(acceptHeader, forHTTPHeaderField: "Accept")
        } else {
            request.setValue("text/html, application/json, text/plain, */*;q=0.8", forHTTPHeaderField: "Accept")
        }

        do {
            let result = try await performCappedFetch(request: request, maxBytes: maxWebFetchBytes)
            let statusCode = result.httpResponse.statusCode
            let finalURL = LCAgentKeychain.scrubSecrets(from: (result.httpResponse.url ?? validatedURL).absoluteString)
            let contentType = result.httpResponse.value(forHTTPHeaderField: "Content-Type") ?? "(unspecified)"
            let contentLengthHeader = result.httpResponse.value(forHTTPHeaderField: "Content-Length")

            var lines: [String] = [
                "HTTP \(statusCode) (\(method))",
                "- final_url: \(finalURL)",
                "- content_type: \(contentType)"
            ]

            if method == "HEAD" {
                if let contentLengthHeader {
                    lines.append("- content_length: \(contentLengthHeader) bytes")
                }
                let interestingHeaders = [
                    "Last-Modified", "ETag", "Cache-Control", "Location",
                    "Content-Disposition", "Accept-Ranges"
                ]
                for key in interestingHeaders {
                    if let val = result.httpResponse.value(forHTTPHeaderField: key), !val.isEmpty {
                        lines.append("- \(key.lowercased()): \(LCAgentKeychain.scrubSecrets(from: val))")
                    }
                }
                let isErr = !(200...399).contains(statusCode)
                return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"), isError: isErr)
            }

            let byteNote = result.wasStreamTruncated
                ? "\(result.data.count) bytes (stream capped at \(formatBytes(Int64(maxWebFetchBytes))))"
                : "\(result.data.count) bytes"
            lines.append("- byte_length: \(byteNote)")

            let formattedBody = formatFetchedBody(data: result.data, contentType: contentType)
            let scrubbedBody = LCAgentKeychain.scrubSecrets(from: formattedBody)
            let (clippedBody, wasCharTruncated) = truncateCharacters(scrubbedBody, limit: maxChars)

            lines.append("")
            lines.append("--- Body ---")
            lines.append(clippedBody)
            if wasCharTruncated {
                lines.append("\n… [truncated to \(maxChars) chars of \(scrubbedBody.count) chars; pass a larger max_chars up to \(maxWebFetchChars)]")
            }

            let isErr = !(200...299).contains(statusCode)
            return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"), isError: isErr)
        } catch {
            return errorOutcome("web_fetch failed: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    // MARK: - 3. download_file

    static func executeDownloadFile(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> LCAgentToolExecutionOutcome {
        let rawURL = trimmedArg(args, "url")
        guard !rawURL.isEmpty else {
            return errorOutcome("Missing required parameter 'url'.")
        }

        let validatedURL: URL
        do {
            validatedURL = try validateSafeExternalURL(rawURL)
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }

        if let blocked = await LCAgentNetworkTools.gateLocalURL(validatedURL, tool: "download_file") {
            return blocked
        }

        guard !LCStoreCatalog.isStorePage(validatedURL) else {
            return errorOutcome("Open Apple product and invitation pages through Discover. A file download needs a direct URL.")
        }
        let scopeRaw = trimmedArg(args, "destination_scope").lowercased()
        let scope = scopeRaw.isEmpty ? "tmp" : scopeRaw
        let rootURL: URL
        switch scope {
        case "documents":
            rootURL = LCPath.docPath
        case "studio_projects":
            rootURL = LCPath.studioProjectsPath
        case "tmp":
            rootURL = FileManager.default.temporaryDirectory
        default:
            return errorOutcome("Invalid destination_scope '\(scopeRaw)'. Allowed: 'documents', 'studio_projects', 'tmp'.")
        }

        let relativePath = trimmedArg(args, "relative_path")
        guard !relativePath.isEmpty else {
            return errorOutcome("Missing required parameter 'relative_path'.")
        }

        let expectedSHA256: String? = {
            let s = trimmedArg(args, "expected_sha256").lowercased()
            return s.isEmpty ? nil : s
        }()
        if let sha = expectedSHA256 {
            let hexChars = CharacterSet(charactersIn: "0123456789abcdef")
            guard sha.count == 64 && sha.unicodeScalars.allSatisfy({ hexChars.contains($0) }) else {
                return errorOutcome("Invalid 'expected_sha256'. Expected a 64-character hexadecimal SHA-256 digest.")
            }
        }

        let overwrite = args["overwrite"]?.boolValue ?? false
        let confirmed = args["confirm"]?.boolValue ?? false

        let destinationURL: URL
        do {
            destinationURL = try resolveSafeDownloadDestination(
                rootURL: rootURL,
                scope: scope,
                relativePath: relativePath
            )
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        let fileAlreadyExists = fm.fileExists(atPath: destinationURL.path, isDirectory: &isDir)
        if fileAlreadyExists {
            if isDir.boolValue {
                return errorOutcome("Destination '\(relativePath)' in '\(scope)' is an existing directory.")
            }
            guard overwrite else {
                return errorOutcome("Destination file '\(relativePath)' already exists in '\(scope)'. Pass overwrite=true and confirm=true to replace it.")
            }
            guard confirmed else {
                return errorOutcome("Overwriting existing file '\(relativePath)' in '\(scope)' requires explicit confirm=true.")
            }
        }

        // Stage download into a temporary file in tmp/ first so failures leave zero clutter in target dirs.
        let stagingDir = fm.temporaryDirectory
        let stagingURL = stagingDir.appendingPathComponent(".lc_agent_dl_\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: stagingURL) }

        var request = URLRequest(url: validatedURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 300
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(agentUserAgent, forHTTPHeaderField: "User-Agent")

        let fileLabel = destinationURL.lastPathComponent
        await MainActor.run {
            progressHandler?("Downloading \(fileLabel)…", "Connecting…")
        }

        do {
            let dlResult = try await performStreamingDownload(
                request: request,
                stagingURL: stagingURL,
                maxBytes: maxDownloadBytes,
                fileLabel: fileLabel,
                progressHandler: progressHandler
            )

            if let expected = expectedSHA256, dlResult.sha256 != expected {
                return errorOutcome(
                    """
                    SHA-256 verification failed for '\(fileLabel)':
                    - expected: \(expected)
                    - actual:   \(dlResult.sha256)
                    Downloaded staging file was discarded.
                    """
                )
            }

            // Re-validate destination containment right before atomic placement.
            let verifiedDest = try resolveSafeDownloadDestination(
                rootURL: rootURL,
                scope: scope,
                relativePath: relativePath
            )
            let parentDir = verifiedDest.deletingLastPathComponent()
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

            // Re-check canonical parent containment after directory creation.
            let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
            let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
            let canonicalParent = parentDir.resolvingSymlinksInPath().standardizedFileURL.path
            guard canonicalParent == canonicalRoot || canonicalParent.hasPrefix(rootPrefix) else {
                return errorOutcome("Blocked symlink escape on destination parent directory.")
            }

            // Move staging file into a same-directory sibling so replaceItemAt / moveItem is atomic.
            let siblingTemp = parentDir.appendingPathComponent(".\(verifiedDest.lastPathComponent).lc_atomic_\(UUID().uuidString.prefix(8)).tmp")
            defer { try? fm.removeItem(at: siblingTemp) }
            try fm.moveItem(at: stagingURL, to: siblingTemp)

            var didOverwrite = false
            if fm.fileExists(atPath: verifiedDest.path) {
                guard overwrite && confirmed else {
                    return errorOutcome("Destination file '\(relativePath)' appeared concurrently; overwrite=true and confirm=true required.")
                }
                _ = try fm.replaceItemAt(verifiedDest, withItemAt: siblingTemp)
                didOverwrite = true
            } else {
                try fm.moveItem(at: siblingTemp, to: verifiedDest)
            }

            await MainActor.run {
                progressHandler?("Downloaded \(fileLabel)", formatBytes(dlResult.bytesWritten))
            }

            let finalURL = LCAgentKeychain.scrubSecrets(from: (dlResult.httpResponse.url ?? validatedURL).absoluteString)
            return LCAgentToolExecutionOutcome(
                content: """
                Downloaded file successfully:
                - final_url: \(finalURL)
                - status_code: \(dlResult.httpResponse.statusCode)
                - destination_scope: \(scope)
                - relative_path: \(relativePath)
                - full_path: \(verifiedDest.path)
                - size: \(formatBytes(dlResult.bytesWritten)) (\(dlResult.bytesWritten) bytes)
                - sha256: \(dlResult.sha256)
                - sha256_verified: \(expectedSHA256 != nil)
                - overwrote: \(didOverwrite)
                """
            )
        } catch {
            return errorOutcome("download_file failed: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }
}
