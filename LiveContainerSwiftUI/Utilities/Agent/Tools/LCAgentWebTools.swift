//
//  LCAgentWebTools.swift
//  LiveContainerSwiftUI
//
//  Safe, sandboxed web, GitHub API, and streaming file download tools for the
//  on-device LiveContainer AI Agent:
//  - `web_fetch`: HTTP(S) GET/HEAD fetcher with SSRF/metadata blocking, HTML-to-text
//    stripping, JSON pretty-printing, and strict memory/character caps.
//  - `github_search`: Direct GitHub REST API v3 client (`search_repos`, `list_releases`,
//    `list_contents`, `read_file`) for discovering iOS SDKs, toolchains, releases,
//    Swift packages, and source code.
//  - `download_file`: Streaming downloader (up to 512 MB) with incremental SHA-256
//    verification, path-traversal/symlink/protected-file guards, confirm-gated
//    overwrite, and atomic final placement.
//

import CryptoKit
import Foundation

enum LCAgentWebTools {
    private static let defaultWebFetchMaxChars = 24_000
    private static let maxWebFetchChars = 120_000
    private static let maxWebFetchBytes = 4 * 1024 * 1024
    private static let maxDownloadBytes: Int64 = 512 * 1024 * 1024
    private static let maxGitHubReadFileChars = 48_000
    private static let maxGitHubRawBytes = 512 * 1024
    private static let agentUserAgent = "LiveContainer-Agent"

    private static let blockedFileNames: Set<String> = [
        "pass.txt",
        "moduleloader.dylib",
        "tweakloader.dylib",
        "moduleinfo.plist",
        "tweakinfo.plist",
        "lcappinfo.plist",
        "lccontainerinfo.plist"
    ]

    private static let blockedFileExtensions: Set<String> = [
        "p12"
    ]

    private static let blockedMetadataHosts: Set<String> = [
        "169.254.169.254",
        "169.254.170.2",
        "169.254.169.253",
        "169.254.169.123",
        "100.100.100.200",
        "fd00:ec2::254",
        "metadata.google.internal",
        "metadata.goog",
        "metadata",
        "instance-data"
    ]

    // MARK: - Tool Definitions

    static let toolDefinitions: [LCAgentToolDefinition] = [
        webFetchDefinition,
        githubSearchDefinition,
        downloadFileDefinition
    ]

    private static let webFetchDefinition = LCAgentToolDefinition(
        name: "web_fetch",
        description: "Fetch a webpage, API endpoint, or raw text/JSON document via HTTP(S) GET or HEAD. Validates URLs (HTTPS or LAN/localhost/Tailscale HTTP; blocks cloud metadata IPs and unsafe schemes), strips HTML scripts/styles/tags into clean readable text, pretty-prints JSON, and returns status code, final URL, content-type, byte length, and body.",
        inputSchema: schema(
            properties: [
                "url": prop("string", "Target URL to fetch (https://, or LAN/localhost/Tailscale http://)."),
                "method": enumProp(["GET", "HEAD"], "HTTP method (default 'GET')."),
                "accept": prop("string", "Optional Accept HTTP header (e.g. 'application/json' or 'text/plain')."),
                "max_chars": prop("integer", "Maximum response body characters to return (default 24000, max 120000).")
            ],
            required: ["url"]
        )
    )

    private static let githubSearchDefinition = LCAgentToolDefinition(
        name: "github_search",
        description: "Query GitHub REST API (https://api.github.com) to search repositories, list releases & downloadable assets, browse repository directory contents, or read source files (iOS SDKs, LCToolchain releases, Swift packages, ObjC/Swift code).",
        inputSchema: schema(
            properties: [
                "action": enumProp(
                    ["search_repos", "list_releases", "list_contents", "read_file"],
                    "GitHub API action to perform."
                ),
                "query": prop("string", "Search query for 'search_repos' (e.g. 'iPhoneOS sdk' or 'swift language:swift')."),
                "owner": prop("string", "Repository owner/organization (for list_releases, list_contents, read_file)."),
                "repo": prop("string", "Repository name, or 'owner/repo' shorthand (for list_releases, list_contents, read_file)."),
                "path": prop("string", "Repository-relative file or directory path (optional for list_contents, required for read_file)."),
                "ref": prop("string", "Optional branch, tag, or commit SHA for list_contents / read_file."),
                "limit": prop("integer", "Maximum results to return (default 10, max 30).")
            ],
            required: ["action"]
        )
    )

    private static let downloadFileDefinition = LCAgentToolDefinition(
        name: "download_file",
        description: "Stream-download a file over HTTP(S) (max 512 MB) into LiveContainer's sandbox ('documents', 'studio_projects', or 'tmp' — default 'tmp'), compute SHA-256 (verifying expected_sha256 if provided), and atomically write to disk. Blocks path traversal, symlink escapes, and protected system files (.p12, pass.txt, Applications/, ModuleLoader.dylib). Overwriting an existing file requires overwrite=true and confirm=true.",
        inputSchema: schema(
            properties: [
                "url": prop("string", "Source URL to download (https://, or LAN/localhost/Tailscale http://)."),
                "destination_scope": enumProp(
                    ["documents", "studio_projects", "tmp"],
                    "Destination sandbox root: 'documents', 'studio_projects', or 'tmp' (default 'tmp')."
                ),
                "relative_path": prop("string", "Relative destination file path inside destination_scope (e.g. 'Downloads/file.zip')."),
                "expected_sha256": prop("string", "Optional expected 64-character hex SHA-256 digest for integrity verification."),
                "overwrite": prop("boolean", "Allow overwriting an existing file (default false; requires confirm=true if file exists)."),
                "confirm": prop("boolean", "Must be true when overwriting an existing destination file.")
            ],
            required: ["url", "relative_path"]
        )
    )

    // MARK: - Execution Dispatcher

    static func execute(
        toolCall: LCAgentToolCall,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> LCAgentToolExecutionOutcome? {
        let args = toolCall.decodedArguments() ?? [:]

        switch toolCall.name {
        case "web_fetch":
            return await executeWebFetch(args: args)
        case "github_search":
            return await executeGitHubSearch(args: args)
        case "download_file":
            return await executeDownloadFile(args: args, progressHandler: progressHandler)
        default:
            return nil
        }
    }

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

    // MARK: - 2. github_search

    static func executeGitHubSearch(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action'. Allowed: search_repos, list_releases, list_contents, read_file.")
        }

        let limit = min(max(1, args["limit"]?.intValue ?? 10), 30)

        switch action {
        case "search_repos":
            let query = trimmedArg(args, "query")
            guard !query.isEmpty else {
                return errorOutcome("Missing required parameter 'query' for github_search(action: 'search_repos').")
            }
            var comps = URLComponents(string: "https://api.github.com/search/repositories")!
            comps.queryItems = [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "per_page", value: String(limit)),
                URLQueryItem(name: "sort", value: "stars"),
                URLQueryItem(name: "order", value: "desc")
            ]
            guard let url = comps.url else {
                return errorOutcome("Could not build GitHub search URL for query '\(query)'.")
            }
            return await executeGitHubSearchRepos(url: url, query: query)

        case "list_releases":
            guard let (owner, repo) = resolveGitHubOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            var comps = URLComponents()
            comps.scheme = "https"
            comps.host = "api.github.com"
            comps.path = "/repos/\(owner)/\(repo)/releases"
            comps.queryItems = [URLQueryItem(name: "per_page", value: String(limit))]
            guard let url = comps.url else {
                return errorOutcome("Could not build GitHub releases URL for '\(owner)/\(repo)'.")
            }
            return await executeGitHubListReleases(url: url, owner: owner, repo: repo)

        case "list_contents":
            guard let (owner, repo) = resolveGitHubOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            let rawPath = trimmedArg(args, "path").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard isSafeGitHubRepoPath(rawPath) else {
                return errorOutcome("Invalid repository path '\(rawPath)'.")
            }
            let ref = trimmedArg(args, "ref")
            guard let url = buildGitHubContentsURL(owner: owner, repo: repo, path: rawPath, ref: ref) else {
                return errorOutcome("Could not build GitHub contents URL for '\(owner)/\(repo)/\(rawPath)'.")
            }
            return await executeGitHubListContents(url: url, owner: owner, repo: repo, path: rawPath, limit: limit)

        case "read_file":
            guard let (owner, repo) = resolveGitHubOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            let rawPath = trimmedArg(args, "path").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !rawPath.isEmpty, isSafeGitHubRepoPath(rawPath) else {
                return errorOutcome("Missing or invalid required parameter 'path' for github_search(action: 'read_file').")
            }
            let ref = trimmedArg(args, "ref")
            guard let url = buildGitHubContentsURL(owner: owner, repo: repo, path: rawPath, ref: ref) else {
                return errorOutcome("Could not build GitHub file URL for '\(owner)/\(repo)/\(rawPath)'.")
            }
            return await executeGitHubReadFile(url: url, owner: owner, repo: repo, path: rawPath, ref: ref)

        default:
            return errorOutcome("Unknown github_search action '\(action)'. Allowed: search_repos, list_releases, list_contents, read_file.")
        }
    }

    private static func performGitHubAPIRequest(url: URL) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 25
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue(agentUserAgent, forHTTPHeaderField: "User-Agent")
        if url.scheme?.lowercased() == "https",
           url.host?.lowercased() == "api.github.com",
           let token = LCAgentKeychain.loadGitHubToken(),
           !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let fetched = try await performCappedFetch(request: request, maxBytes: maxWebFetchBytes)
        return (fetched.data, fetched.httpResponse)
    }

    private static func formatGitHubHTTPError(data: Data, response: HTTPURLResponse, context: String) -> LCAgentToolExecutionOutcome {
        let apiMsg: String? = {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let msg = obj["message"] as? String, !msg.isEmpty {
                return msg
            }
            return nil
        }()
        let remaining = response.value(forHTTPHeaderField: "X-RateLimit-Remaining")
        var parts = ["GitHub API error (HTTP \(response.statusCode)) for \(context)"]
        if let apiMsg {
            parts.append(apiMsg)
        }
        if let remaining, remaining == "0" {
            let reset = response.value(forHTTPHeaderField: "X-RateLimit-Reset") ?? "unknown"
            parts.append("Rate limit exhausted (reset epoch: \(reset)).")
        }
        return errorOutcome(LCAgentKeychain.scrubSecrets(from: parts.joined(separator: " — ")))
    }

    private static func executeGitHubSearchRepos(url: URL, query: String) async -> LCAgentToolExecutionOutcome {
        do {
            let (data, response) = try await performGitHubAPIRequest(url: url)
            guard (200...299).contains(response.statusCode) else {
                return formatGitHubHTTPError(data: data, response: response, context: "search_repos '\(query)'")
            }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return errorOutcome("Failed to parse GitHub repository search JSON.")
            }
            let totalCount = root["total_count"] as? Int ?? 0
            let items = root["items"] as? [[String: Any]] ?? []
            if items.isEmpty {
                return LCAgentToolExecutionOutcome(content: "No GitHub repositories matched '\(query)'.")
            }

            var lines: [String] = [
                "GitHub Repository Search '\(query)' (showing \(items.count) of \(totalCount)):"
            ]
            for (idx, repo) in items.enumerated() {
                let fullName = repo["full_name"] as? String ?? "(unknown)"
                let stars = repo["stargazers_count"] as? Int ?? 0
                let lang = repo["language"] as? String ?? "n/a"
                let defaultBranch = repo["default_branch"] as? String ?? "main"
                let updatedAt = repo["updated_at"] as? String ?? ""
                let htmlURL = repo["html_url"] as? String ?? ""
                let desc = ((repo["description"] as? String) ?? "")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let topics = (repo["topics"] as? [String] ?? []).prefix(5)
                lines.append("\(idx + 1). \(fullName) ★\(stars) | lang=\(lang) | branch=\(defaultBranch) | updated=\(updatedAt)")
                if !desc.isEmpty {
                    lines.append("   \(truncateCharacters(desc, limit: 220).0)")
                }
                if !topics.isEmpty {
                    lines.append("   topics: \(topics.joined(separator: ", "))")
                }
                if !htmlURL.isEmpty {
                    lines.append("   url: \(htmlURL)")
                }
            }
            return scrubbedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("github_search(search_repos) failed: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    private static func executeGitHubListReleases(url: URL, owner: String, repo: String) async -> LCAgentToolExecutionOutcome {
        do {
            let (data, response) = try await performGitHubAPIRequest(url: url)
            guard (200...299).contains(response.statusCode) else {
                return formatGitHubHTTPError(data: data, response: response, context: "list_releases '\(owner)/\(repo)'")
            }
            guard let releases = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                return errorOutcome("Failed to parse GitHub releases JSON for '\(owner)/\(repo)'.")
            }
            if releases.isEmpty {
                return LCAgentToolExecutionOutcome(content: "No GitHub releases found for '\(owner)/\(repo)'.")
            }

            var lines: [String] = ["GitHub Releases for \(owner)/\(repo) (\(releases.count)):"]
            for release in releases {
                let tag = release["tag_name"] as? String ?? "(untagged)"
                let name = (release["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let publishedAt = release["published_at"] as? String ?? ""
                let prerelease = (release["prerelease"] as? Bool) == true
                let draft = (release["draft"] as? Bool) == true
                var flags: [String] = []
                if prerelease { flags.append("prerelease") }
                if draft { flags.append("draft") }
                let flagText = flags.isEmpty ? "" : " [\(flags.joined(separator: ", "))]"
                let titleText = (!name.isEmpty && name != tag) ? " — \(name)" : ""
                lines.append("\n- \(tag)\(titleText)\(flagText) | published=\(publishedAt)")

                if let body = release["body"] as? String {
                    let cleaned = body.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        let summary = truncateCharacters(cleaned, limit: 300).0
                            .replacingOccurrences(of: "\r\n", with: "\n")
                            .replacingOccurrences(of: "\n", with: " ")
                        lines.append("  notes: \(summary)")
                    }
                }

                let assets = release["assets"] as? [[String: Any]] ?? []
                if assets.isEmpty {
                    lines.append("  assets: (none)")
                } else {
                    lines.append("  assets (\(assets.count)):")
                    for asset in assets {
                        let assetName = asset["name"] as? String ?? "(unnamed)"
                        let sizeNum = (asset["size"] as? NSNumber)?.int64Value ?? 0
                        let contentType = asset["content_type"] as? String ?? ""
                        let dlURL = asset["browser_download_url"] as? String ?? ""
                        let digest = (asset["digest"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        var meta = "\(formatBytes(sizeNum)) (\(sizeNum) B)"
                        if !contentType.isEmpty { meta += ", \(contentType)" }
                        if let digest, !digest.isEmpty { meta += ", digest=\(digest)" }
                        lines.append("    • \(assetName) [\(meta)]")
                        if !dlURL.isEmpty {
                            lines.append("      download_url: \(dlURL)")
                        }
                    }
                }
            }
            return scrubbedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("github_search(list_releases) failed: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    private static func executeGitHubListContents(
        url: URL,
        owner: String,
        repo: String,
        path: String,
        limit: Int
    ) async -> LCAgentToolExecutionOutcome {
        do {
            let (data, response) = try await performGitHubAPIRequest(url: url)
            guard (200...299).contains(response.statusCode) else {
                return formatGitHubHTTPError(data: data, response: response, context: "list_contents '\(owner)/\(repo)/\(path)'")
            }
            let parsed = try JSONSerialization.jsonObject(with: data)
            if let items = parsed as? [[String: Any]] {
                let displayPath = path.isEmpty ? "/" : path
                if items.isEmpty {
                    return LCAgentToolExecutionOutcome(content: "Directory '\(displayPath)' in \(owner)/\(repo) is empty.")
                }
                let sorted = items.sorted { lhs, rhs in
                    let lType = lhs["type"] as? String ?? ""
                    let rType = rhs["type"] as? String ?? ""
                    if lType != rType {
                        return lType == "dir"
                    }
                    let lName = lhs["name"] as? String ?? ""
                    let rName = rhs["name"] as? String ?? ""
                    return lName.localizedCaseInsensitiveCompare(rName) == .orderedAscending
                }
                let shown = sorted.prefix(limit)
                var lines: [String] = [
                    "GitHub Contents \(owner)/\(repo):\(displayPath) (showing \(shown.count) of \(items.count)):"
                ]
                for item in shown {
                    let type = item["type"] as? String ?? "file"
                    let itemPath = item["path"] as? String ?? (item["name"] as? String ?? "")
                    let size = (item["size"] as? NSNumber)?.int64Value ?? 0
                    let dlURL = item["download_url"] as? String
                    if type == "dir" {
                        lines.append("- [dir]  \(itemPath)/")
                    } else {
                        var line = "- [\(type)] \(itemPath) (\(formatBytes(size)))"
                        if let dlURL, !dlURL.isEmpty {
                            line += " | raw: \(dlURL)"
                        }
                        lines.append(line)
                    }
                }
                if sorted.count > limit {
                    lines.append("… (\(sorted.count - limit) more item(s); pass limit up to 30 or narrow 'path')")
                }
                return scrubbedOutcome(lines.joined(separator: "\n"))
            } else if let fileObj = parsed as? [String: Any] {
                let itemPath = fileObj["path"] as? String ?? path
                let size = (fileObj["size"] as? NSNumber)?.int64Value ?? 0
                let sha = fileObj["sha"] as? String ?? ""
                let dlURL = fileObj["download_url"] as? String ?? ""
                return scrubbedOutcome(
                    """
                    GitHub File Metadata (\(owner)/\(repo)):
                    - path: \(itemPath)
                    - size: \(formatBytes(size)) (\(size) bytes)
                    - sha: \(sha)
                    - download_url: \(dlURL)
                    (Use github_search(action: 'read_file') to view file contents.)
                    """
                )
            } else {
                return errorOutcome("Unexpected GitHub contents JSON response for '\(owner)/\(repo)/\(path)'.")
            }
        } catch {
            return errorOutcome("github_search(list_contents) failed: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    private static func executeGitHubReadFile(
        url: URL,
        owner: String,
        repo: String,
        path: String,
        ref: String
    ) async -> LCAgentToolExecutionOutcome {
        do {
            let (data, response) = try await performGitHubAPIRequest(url: url)
            guard (200...299).contains(response.statusCode) else {
                return formatGitHubHTTPError(data: data, response: response, context: "read_file '\(owner)/\(repo)/\(path)'")
            }
            guard let fileObj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return errorOutcome("Path '\(path)' in '\(owner)/\(repo)' is a directory, not a file. Use action='list_contents'.")
            }
            let type = fileObj["type"] as? String ?? "file"
            guard type == "file" else {
                return errorOutcome("Path '\(path)' in '\(owner)/\(repo)' has type '\(type)', not 'file'.")
            }

            let size = (fileObj["size"] as? NSNumber)?.int64Value ?? 0
            let sha = fileObj["sha"] as? String ?? ""
            let dlURLString = fileObj["download_url"] as? String

            var rawBytes: Data?
            if let encoding = fileObj["encoding"] as? String,
               encoding.lowercased() == "base64",
               let base64Str = fileObj["content"] as? String {
                let compact = base64Str.filter { !$0.isWhitespace && !$0.isNewline }
                rawBytes = Data(base64Encoded: compact)
            } else if let dlURLString, let dlURL = try? validateSafeExternalURL(dlURLString) {
                var rawReq = URLRequest(url: dlURL)
                rawReq.httpMethod = "GET"
                rawReq.timeoutInterval = 25
                rawReq.setValue(agentUserAgent, forHTTPHeaderField: "User-Agent")
                let fetched = try await performCappedFetch(request: rawReq, maxBytes: maxGitHubRawBytes)
                if (200...299).contains(fetched.httpResponse.statusCode) {
                    rawBytes = fetched.data
                }
            }

            guard let fileData = rawBytes else {
                return errorOutcome("Could not decode contents of '\(owner)/\(repo)/\(path)' (size=\(formatBytes(size))).")
            }

            guard let text = String(data: fileData, encoding: .utf8), !looksBinary(fileData) else {
                return scrubbedOutcome(
                    """
                    GitHub File '\(owner)/\(repo)/\(path)' appears to be binary (\(formatBytes(size))).
                    - sha: \(sha)
                    - download_url: \(dlURLString ?? "(none)")
                    Use download_file to save binary files into the sandbox.
                    """
                )
            }

            let scrubbed = LCAgentKeychain.scrubSecrets(from: text)
            let (clipped, wasTruncated) = truncateCharacters(scrubbed, limit: maxGitHubReadFileChars)
            var lines: [String] = [
                "GitHub File: \(owner)/\(repo)/\(path)\(ref.isEmpty ? "" : " @ \(ref)")",
                "- size: \(formatBytes(size)) (\(size) bytes) | sha: \(sha)"
            ]
            if let dlURLString, !dlURLString.isEmpty {
                lines.append("- download_url: \(dlURLString)")
            }
            lines.append("")
            lines.append(clipped)
            if wasTruncated {
                lines.append("\n… [truncated to \(maxGitHubReadFileChars) chars of \(scrubbed.count) chars]")
            }
            return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("github_search(read_file) failed: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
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

    // MARK: - URL Validation & Safe Networking

    static func validateSafeExternalURL(_ raw: String) throws -> URL {
        let url = try LCAgentEndpointValidator.validate(raw)
        guard let host = url.host else {
            throw LCAgentError.invalidEndpointURL("URL is missing a host.")
        }
        if isBlockedMetadataHost(host) {
            throw LCAgentError.invalidEndpointURL("Blocked access to cloud/instance metadata host '\(host)'.")
        }
        return url
    }

    private static func isBlockedMetadataHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.hasSuffix(".") {
            host = String(host.dropLast())
        }
        if blockedMetadataHosts.contains(host) {
            return true
        }
        if host.hasSuffix(".metadata.google.internal") || host.hasPrefix("169.254.169.") {
            return true
        }
        return false
    }

    private struct CappedFetchResult: Sendable {
        let data: Data
        let httpResponse: HTTPURLResponse
        let wasStreamTruncated: Bool
    }

    private final class CappedFetchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let maxBytes: Int
        private var buffer = Data()
        private var httpResponse: HTTPURLResponse?
        private var wasTruncated = false
        private var customError: Error?
        private var isCancelled = false
        private var activeTask: URLSessionDataTask?
        private var continuation: CheckedContinuation<CappedFetchResult, Error>?

        init(maxBytes: Int) {
            self.maxBytes = maxBytes
            super.init()
        }

        func start(task: URLSessionDataTask, continuation cont: CheckedContinuation<CappedFetchResult, Error>) {
            lock.lock()
            if isCancelled {
                lock.unlock()
                task.cancel()
                cont.resume(throwing: CancellationError())
                return
            }
            activeTask = task
            continuation = cont
            lock.unlock()
            task.resume()
        }

        func cancel() {
            lock.lock()
            isCancelled = true
            let task = activeTask
            lock.unlock()
            task?.cancel()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let targetURL = request.url else {
                lock.lock()
                customError = LCAgentError.invalidEndpointURL("Redirect target URL is missing.")
                lock.unlock()
                completionHandler(nil)
                return
            }
            do {
                _ = try LCAgentWebTools.validateSafeExternalURL(targetURL.absoluteString)
                var sanitizedRequest = request
                if targetURL.host?.lowercased() != response.url?.host?.lowercased() {
                    sanitizedRequest.setValue(nil, forHTTPHeaderField: "Authorization")
                }
                completionHandler(sanitizedRequest)
            } catch {
                lock.lock()
                customError = error
                lock.unlock()
                completionHandler(nil)
            }
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                lock.lock()
                customError = LCAgentError.invalidEndpointURL("Received non-HTTP response.")
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            lock.lock()
            httpResponse = http
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            var shouldCancel = false
            lock.lock()
            let remaining = maxBytes - buffer.count
            if remaining <= 0 {
                wasTruncated = true
                shouldCancel = true
            } else if data.count > remaining {
                buffer.append(data.prefix(remaining))
                wasTruncated = true
                shouldCancel = true
            } else {
                buffer.append(data)
            }
            lock.unlock()

            if shouldCancel {
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let cont = continuation
            continuation = nil
            let capturedError = customError
            let capturedResponse = httpResponse
            let capturedData = buffer
            let capturedTruncated = wasTruncated
            lock.unlock()

            guard let cont else { return }

            if let capturedError {
                cont.resume(throwing: capturedError)
                return
            }

            if capturedTruncated, let capturedResponse {
                cont.resume(returning: CappedFetchResult(
                    data: capturedData,
                    httpResponse: capturedResponse,
                    wasStreamTruncated: true
                ))
                return
            }

            if let error {
                cont.resume(throwing: error)
                return
            }

            guard let capturedResponse else {
                cont.resume(throwing: LCAgentError.invalidEndpointURL("No HTTP response received."))
                return
            }

            cont.resume(returning: CappedFetchResult(
                data: capturedData,
                httpResponse: capturedResponse,
                wasStreamTruncated: capturedTruncated
            ))
        }
    }

    private static func performCappedFetch(request: URLRequest, maxBytes: Int) async throws -> CappedFetchResult {
        let delegate = CappedFetchDelegate(maxBytes: maxBytes)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = request.timeoutInterval
        config.timeoutIntervalForResource = max(30, request.timeoutInterval)
        config.httpCookieStorage = nil
        config.urlCache = nil

        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                delegate.start(task: task, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    private struct StreamingDownloadResult: Sendable {
        let httpResponse: HTTPURLResponse
        let bytesWritten: Int64
        let sha256: String
    }

    private final class StreamingDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let stagingURL: URL
        private let maxBytes: Int64
        private let fileLabel: String
        private let progressHandler: (@MainActor @Sendable (String, String) -> Void)?

        private var fileHandle: FileHandle?
        private var hasher = SHA256()
        private var bytesWritten: Int64 = 0
        private var expectedBytes: Int64 = -1
        private var httpResponse: HTTPURLResponse?
        private var customError: Error?
        private var lastProgressDate = Date.distantPast
        private var isCancelled = false
        private var activeTask: URLSessionDataTask?
        private var continuation: CheckedContinuation<StreamingDownloadResult, Error>?

        init(
            stagingURL: URL,
            maxBytes: Int64,
            fileLabel: String,
            progressHandler: (@MainActor @Sendable (String, String) -> Void)?
        ) {
            self.stagingURL = stagingURL
            self.maxBytes = maxBytes
            self.fileLabel = fileLabel
            self.progressHandler = progressHandler
            super.init()
        }

        func start(task: URLSessionDataTask, continuation cont: CheckedContinuation<StreamingDownloadResult, Error>) {
            lock.lock()
            if isCancelled {
                lock.unlock()
                task.cancel()
                cont.resume(throwing: CancellationError())
                return
            }
            activeTask = task
            continuation = cont
            lock.unlock()
            task.resume()
        }

        func cancel() {
            lock.lock()
            isCancelled = true
            let task = activeTask
            lock.unlock()
            task?.cancel()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let targetURL = request.url else {
                lock.lock()
                customError = LCAgentError.invalidEndpointURL("Redirect target URL is missing.")
                lock.unlock()
                completionHandler(nil)
                return
            }
            do {
                _ = try LCAgentWebTools.validateSafeExternalURL(targetURL.absoluteString)
                var sanitizedRequest = request
                if targetURL.host?.lowercased() != response.url?.host?.lowercased() {
                    sanitizedRequest.setValue(nil, forHTTPHeaderField: "Authorization")
                }
                completionHandler(sanitizedRequest)
            } catch {
                lock.lock()
                customError = error
                lock.unlock()
                completionHandler(nil)
            }
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                lock.lock()
                customError = LCAgentError.invalidEndpointURL("Received non-HTTP response.")
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            guard (200...299).contains(http.statusCode) else {
                lock.lock()
                customError = LCAgentError.invalidEndpointURL("Download failed with HTTP \(http.statusCode).")
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            if http.expectedContentLength > maxBytes {
                lock.lock()
                customError = LCAgentError.invalidEndpointURL(
                    "Remote file size (\(LCAgentWebTools.formatBytes(http.expectedContentLength))) exceeds the 512 MB download limit."
                )
                lock.unlock()
                completionHandler(.cancel)
                return
            }

            do {
                let fm = FileManager.default
                if fm.fileExists(atPath: stagingURL.path) {
                    try fm.removeItem(at: stagingURL)
                }
                fm.createFile(atPath: stagingURL.path, contents: nil)
                let handle = try FileHandle(forWritingTo: stagingURL)
                lock.lock()
                fileHandle = handle
                httpResponse = http
                expectedBytes = http.expectedContentLength
                lock.unlock()
                completionHandler(.allow)
            } catch {
                lock.lock()
                customError = error
                lock.unlock()
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            var shouldCancel = false
            var progressDetail: String? = nil

            lock.lock()
            let nextTotal = bytesWritten + Int64(data.count)
            if nextTotal > maxBytes {
                customError = LCAgentError.invalidEndpointURL("Download exceeded the 512 MB safety limit and was aborted.")
                shouldCancel = true
            } else if let handle = fileHandle {
                do {
                    try handle.write(contentsOf: data)
                    hasher.update(data: data)
                    bytesWritten = nextTotal

                    let now = Date()
                    if progressHandler != nil && now.timeIntervalSince(lastProgressDate) >= 0.35 {
                        lastProgressDate = now
                        if expectedBytes > 0 {
                            let pct = min(100, Int((Double(bytesWritten) / Double(expectedBytes) * 100.0).rounded()))
                            progressDetail = "\(pct)% · \(LCAgentWebTools.formatBytes(bytesWritten)) / \(LCAgentWebTools.formatBytes(expectedBytes))"
                        } else {
                            progressDetail = LCAgentWebTools.formatBytes(bytesWritten)
                        }
                    }
                } catch {
                    customError = error
                    shouldCancel = true
                }
            }
            lock.unlock()

            if shouldCancel {
                dataTask.cancel()
                return
            }

            if let detail = progressDetail, let handler = progressHandler {
                let label = fileLabel
                Task { @MainActor in
                    handler("Downloading \(label)…", detail)
                }
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let cont = continuation
            continuation = nil
            let handle = fileHandle
            fileHandle = nil
            let capturedError = customError
            let capturedResponse = httpResponse
            let capturedBytes = bytesWritten
            let digest = hasher.finalize()
            lock.unlock()

            try? handle?.close()

            guard let cont else { return }

            if let capturedError {
                cont.resume(throwing: capturedError)
                return
            }
            if let error {
                cont.resume(throwing: error)
                return
            }
            guard let capturedResponse else {
                cont.resume(throwing: LCAgentError.invalidEndpointURL("No HTTP response received."))
                return
            }

            let hex = digest.map { String(format: "%02x", $0) }.joined()
            cont.resume(returning: StreamingDownloadResult(
                httpResponse: capturedResponse,
                bytesWritten: capturedBytes,
                sha256: hex
            ))
        }
    }

    private static func performStreamingDownload(
        request: URLRequest,
        stagingURL: URL,
        maxBytes: Int64,
        fileLabel: String,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async throws -> StreamingDownloadResult {
        let delegate = StreamingDownloadDelegate(
            stagingURL: stagingURL,
            maxBytes: maxBytes,
            fileLabel: fileLabel,
            progressHandler: progressHandler
        )
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 600
        config.httpCookieStorage = nil
        config.urlCache = nil

        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                delegate.start(task: task, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    // MARK: - Path Safety Helpers

    private static func resolveSafeDownloadDestination(
        rootURL: URL,
        scope: String,
        relativePath: String
    ) throws -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: rootURL.path) {
            try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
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

        // Guard against protected directories & system/signing files.
        if scope == "documents",
           let first = components.first?.lowercased(),
           first == "applications" {
            throw LCAgentError.invalidEndpointURL("Blocked writing into protected 'Applications/' directory.")
        }

        for comp in components {
            let lower = comp.lowercased()
            if blockedFileNames.contains(lower) {
                throw LCAgentError.invalidEndpointURL("Blocked writing to protected system file '\(comp)'.")
            }
            let ext = (comp as NSString).pathExtension.lowercased()
            if blockedFileExtensions.contains(ext) {
                throw LCAgentError.invalidEndpointURL("Blocked writing to protected credential file type '.\(ext)'.")
            }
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

    // MARK: - GitHub Helpers

    private static func resolveGitHubOwnerRepo(args: [String: LCJSONValue]) -> (owner: String, repo: String)? {
        var owner = trimmedArg(args, "owner")
        var repo = trimmedArg(args, "repo")
        if owner.isEmpty && repo.contains("/") {
            let parts = repo.split(separator: "/", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                owner = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                repo = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if repo.hasSuffix(".git") {
            repo = String(repo.dropLast(4))
        }
        guard isSafeGitHubIdentifier(owner), isSafeGitHubIdentifier(repo) else {
            return nil
        }
        return (owner, repo)
    }

    private static func isSafeGitHubIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 128, value != ".", value != ".." else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func isSafeGitHubRepoPath(_ path: String) -> Bool {
        if path.isEmpty { return true }
        guard !path.contains("\\"), !path.contains("\0") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        for part in parts where part.isEmpty || part == "." || part == ".." {
            return false
        }
        return true
    }

    private static func buildGitHubContentsURL(owner: String, repo: String, path: String, ref: String) -> URL? {
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "api.github.com"
        comps.path = path.isEmpty
            ? "/repos/\(owner)/\(repo)/contents"
            : "/repos/\(owner)/\(repo)/contents/\(path)"
        if !ref.isEmpty {
            comps.queryItems = [URLQueryItem(name: "ref", value: ref)]
        }
        return comps.url
    }

    // MARK: - Content Formatting & HTML Stripping

    private static func formatFetchedBody(data: Data, contentType: String) -> String {
        guard !data.isEmpty else { return "(empty response body)" }
        let lowerCT = contentType.lowercased()

        if lowerCT.contains("application/json") || lowerCT.contains("+json") {
            if let obj = try? JSONSerialization.jsonObject(with: data),
               let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: pretty, encoding: .utf8) {
                return str
            }
        }

        if lowerCT.contains("text/html") || lowerCT.contains("application/xhtml") {
            let html = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1)
                ?? ""
            let stripped = stripHTMLToPlainText(html)
            return stripped.isEmpty ? "(HTML document had no extractable text)" : stripped
        }

        if let utf8 = String(data: data, encoding: .utf8), !looksBinary(data) {
            // Auto-pretty-print JSON even if server returned text/plain.
            let trimmed = utf8.trimmingCharacters(in: .whitespacesAndNewlines)
            if (trimmed.hasPrefix("{") || trimmed.hasPrefix("[")),
               let obj = try? JSONSerialization.jsonObject(with: data),
               let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: pretty, encoding: .utf8) {
                return str
            }
            return utf8
        }

        let previewBytes = data.prefix(32).map { String(format: "%02x", $0) }.joined(separator: " ")
        return "[Binary content (\(contentType), \(formatBytes(Int64(data.count)))). First bytes: \(previewBytes). Use download_file to save binary payloads to disk.]"
    }

    private static func stripHTMLToPlainText(_ html: String) -> String {
        var working = html

        // Extract <title> if present so page context isn't lost when stripping <head>.
        var titlePrefix = ""
        if let titleRegex = try? NSRegularExpression(pattern: #"<title[^>]*>([\s\S]*?)</title>"#, options: [.caseInsensitive]),
           let match = titleRegex.firstMatch(in: working, range: NSRange(working.startIndex..., in: working)),
           let titleRange = Range(match.range(at: 1), in: working) {
            let rawTitle = decodeHTMLEntities(String(working[titleRange]))
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawTitle.isEmpty {
                titlePrefix = "Title: \(rawTitle)\n\n"
            }
        }

        let removalPatterns: [String] = [
            #"<!--[\s\S]*?-->"#,
            #"<script\b[^>]*>[\s\S]*?</script>"#,
            #"<style\b[^>]*>[\s\S]*?</style>"#,
            #"<noscript\b[^>]*>[\s\S]*?</noscript>"#,
            #"<svg\b[^>]*>[\s\S]*?</svg>"#,
            #"<head\b[^>]*>[\s\S]*?</head>"#
        ]
        for pattern in removalPatterns {
            working = working.replacingOccurrences(of: pattern, with: " ", options: [.regularExpression, .caseInsensitive])
        }

        let newlinePatterns: [(String, String)] = [
            (#"<br\s*/?>"#, "\n"),
            (#"<hr\s*/?>"#, "\n---\n"),
            (#"<li\b[^>]*>"#, "\n• "),
            (#"</(p|div|section|article|main|header|footer|aside|nav|li|tr|h[1-6]|blockquote|pre|ul|ol|table)>"#, "\n"),
            (#"</(td|th)>"#, "\t")
        ]
        for (pattern, replacement) in newlinePatterns {
            working = working.replacingOccurrences(of: pattern, with: replacement, options: [.regularExpression, .caseInsensitive])
        }

        // Strip all remaining tags.
        working = working.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        working = decodeHTMLEntities(working)
        working = working.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")

        // Normalize per-line whitespace and collapse excess blank lines.
        var cleanedLines: [String] = []
        var blankRun = 0
        for rawLine in working.split(separator: "\n", omittingEmptySubsequences: false) {
            let collapsed = String(rawLine)
                .replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            if collapsed.isEmpty {
                blankRun += 1
                if blankRun <= 1 && !cleanedLines.isEmpty {
                    cleanedLines.append("")
                }
            } else {
                blankRun = 0
                cleanedLines.append(collapsed)
            }
        }

        let body = cleanedLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return titlePrefix.isEmpty ? body : (body.isEmpty ? titlePrefix.trimmingCharacters(in: .whitespacesAndNewlines) : titlePrefix + body)
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        var s = text
        let named: [(String, String)] = [
            ("&nbsp;", " "),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'"),
            ("&mdash;", "—"),
            ("&ndash;", "–"),
            ("&hellip;", "…"),
            ("&copy;", "©"),
            ("&reg;", "®"),
            ("&amp;", "&")
        ]
        for (entity, replacement) in named {
            s = s.replacingOccurrences(of: entity, with: replacement)
        }

        // Decode numeric decimal and hex HTML entities (e.g. &#8217; / &#x2019;).
        if let regex = try? NSRegularExpression(pattern: #"&#(x?[0-9A-Fa-f]+);"#) {
            let matches = regex.matches(in: s, range: NSRange(s.startIndex..., in: s))
            for match in matches.reversed() {
                guard let fullRange = Range(match.range, in: s),
                      let codeRange = Range(match.range(at: 1), in: s) else { continue }
                let token = String(s[codeRange])
                let scalarVal: UInt32?
                if token.hasPrefix("x") || token.hasPrefix("X") {
                    scalarVal = UInt32(token.dropFirst(), radix: 16)
                } else {
                    scalarVal = UInt32(token, radix: 10)
                }
                if let val = scalarVal, let scalar = UnicodeScalar(val) {
                    s.replaceSubrange(fullRange, with: String(scalar))
                }
            }
        }
        return s
    }

    private static func looksBinary(_ data: Data) -> Bool {
        let sample = data.prefix(2048)
        guard !sample.isEmpty else { return false }
        var controlCount = 0
        for byte in sample {
            if byte == 0 { return true }
            if byte < 0x09 || (byte > 0x0D && byte < 0x20) {
                controlCount += 1
            }
        }
        return Double(controlCount) / Double(sample.count) > 0.15
    }

    // MARK: - Formatting & Schema Helpers

    private static func sanitizeHeaderValue(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func truncateCharacters(_ text: String, limit: Int) -> (String, Bool) {
        guard text.count > limit else { return (text, false) }
        return (String(text.prefix(limit)), true)
    }

    private static func scrubbedOutcome(_ text: String, isError: Bool = false) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(
            content: LCAgentKeychain.scrubSecrets(from: text),
            isError: isError
        )
    }

    private static func trimmedArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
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
