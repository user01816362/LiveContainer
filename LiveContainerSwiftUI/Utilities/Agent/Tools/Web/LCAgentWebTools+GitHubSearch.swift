//
//  LCAgentWebTools+GitHubSearch.swift
//  LiveContainerSwiftUI
//
//  GitHub REST API v3 search, release listing, directory contents, and file
//  reading (`github_search`).
//

import Foundation

extension LCAgentWebTools {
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
            let displayDLURL = dlURLString.map(stripQueryString(from:))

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
                    - download_url: \(displayDLURL ?? "(none)")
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
            if let displayDLURL, !displayDLURL.isEmpty {
                lines.append("- download_url: \(displayDLURL)")
            }
            lines.append("")
            lines.append(clipped)
            if wasTruncated {
                lines.append("\n… [truncated to \(maxGitHubReadFileChars) chars of \(scrubbed.count) chars]")
            }
            return scrubbedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("github_search(read_file) failed: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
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
}
