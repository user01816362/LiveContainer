//
//  LCAgentLinuxTools+GitHubManage.swift
//  LiveContainerSwiftUI
//
//  Authenticated GitHub API, repository, issue, PR, workflow, release, and
//  bridge status management (`github_manage`).
//

import Foundation

extension LCAgentLinuxTools {
    // MARK: - 4. github_manage

    @MainActor
    static func executeGitHubManage(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action' for github_manage.")
        }

        let gh = LCLinuxGitHubService.shared

        switch action {
        case "status":
            progressHandler?("Checking GitHub status…", "api.github.com")
            await gh.refreshAuthStatus()
            var lines: [String] = [
                "GitHub Authentication & CLI Bridge Status:",
                "- authenticated: \(gh.isAuthenticated)",
                "- auth_method: \(gh.authMethod)"
            ]
            if let profile = gh.profile {
                lines.append("- login: @\(profile.login)")
                if let name = profile.name, !name.isEmpty {
                    lines.append("- name: \(name)")
                }
                if let email = profile.email, !email.isEmpty {
                    lines.append("- email: \(email)")
                }
                if let htmlURL = profile.htmlURL, !htmlURL.isEmpty {
                    lines.append("- profile_url: \(htmlURL)")
                }
            }
            if let masked = LCAgentKeychain.maskedGitHubTokenPreview() {
                lines.append("- token_preview: \(masked)")
            }
            lines.append("- scopes: \(gh.tokenScopes.isEmpty ? "(none / fine-grained token)" : gh.tokenScopes.joined(separator: ", "))")
            let oauthClientID = gh.customOAuthClientID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !oauthClientID.isEmpty {
                lines.append("- oauth_client_id: \(oauthClientID)")
            }

            if gh.isAuthenticated {
                if let (status, data) = try? await gh.apiRequest(method: "GET", path: "/rate_limit", body: nil),
                   (200...299).contains(status),
                   let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let resources = root["resources"] as? [String: Any] {
                    if let core = resources["core"] as? [String: Any],
                       let remaining = core["remaining"] as? Int,
                       let limit = core["limit"] as? Int {
                        lines.append("- rate_limit_core: \(remaining)/\(limit) remaining")
                    }
                    if let search = resources["search"] as? [String: Any],
                       let remaining = search["remaining"] as? Int,
                       let limit = search["limit"] as? Int {
                        lines.append("- rate_limit_search: \(remaining)/\(limit) remaining")
                    }
                }
                lines.append("- linux_bridge: enabled (GH_TOKEN, GITHUB_TOKEN, and /usr/local/bin/lc-git-credential-helper auto-configured in booted Linux OS)")
                lines.append("- github_search_auth: enabled (5,000 req/hr + private repo access)")
            } else {
                lines.append("- linux_bridge: inactive (sign in with a Personal Access Token or OAuth Device Flow in Linux CLI Workspace → Settings)")
            }
            return scrubbedOutcome(lines.joined(separator: "\n"))

        case "list_repos":
            let limit = min(max(1, args["limit"]?.intValue ?? 20), 100)
            let sortRaw = trimmedArg(args, "sort").lowercased()
            let sort = ["updated", "created", "pushed", "full_name"].contains(sortRaw) ? sortRaw : "updated"
            return await performGitHubJSON(
                gh: gh,
                method: "GET",
                path: "/user/repos?sort=\(sort)&per_page=\(limit)",
                context: "list_repos"
            ) { parsed in
                guard let repos = parsed as? [[String: Any]] else {
                    return errorOutcome("Unexpected response format for list_repos.")
                }
                if repos.isEmpty {
                    return scrubbedOutcome("No repositories found for the authenticated GitHub account.")
                }
                var lines: [String] = ["GitHub Repositories (\(repos.count), sort=\(sort)):"]
                for (idx, repo) in repos.enumerated() {
                    let fullName = repo["full_name"] as? String ?? "(unknown)"
                    let isPrivate = (repo["private"] as? Bool) == true
                    let visibility = isPrivate ? "private" : "public"
                    let defaultBranch = repo["default_branch"] as? String ?? "main"
                    let stars = repo["stargazers_count"] as? Int ?? 0
                    let updatedAt = repo["updated_at"] as? String ?? ""
                    let htmlURL = repo["html_url"] as? String ?? ""
                    lines.append("\(idx + 1). \(fullName) [\(visibility)] ★\(stars) | branch=\(defaultBranch) | updated=\(updatedAt)")
                    if let desc = repo["description"] as? String, !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        lines.append("   \(truncateCharacters(desc.replacingOccurrences(of: "\n", with: " "), limit: 180).0)")
                    }
                    if !htmlURL.isEmpty {
                        lines.append("   url: \(htmlURL)")
                    }
                }
                return scrubbedOutcome(lines.joined(separator: "\n"))
            }

        case "create_repo":
            guard args["confirm"]?.boolValue == true else {
                return errorOutcome("Creating a GitHub repository requires explicit confirm=true.")
            }
            let name = trimmedArg(args, "name")
            guard !name.isEmpty else {
                return errorOutcome("Missing required parameter 'name' for github_manage(action: 'create_repo').")
            }
            var body: [String: Any] = [
                "name": name,
                "private": args["private"]?.boolValue ?? true
            ]
            if let description = nonEmptyArg(args, "description") {
                body["description"] = description
            }
            progressHandler?("Creating GitHub repo…", name)
            return await performGitHubJSON(
                gh: gh,
                method: "POST",
                path: "/user/repos",
                body: body,
                context: "create_repo '\(name)'"
            ) { parsed in
                guard let repo = parsed as? [String: Any] else {
                    return errorOutcome("Unexpected response format for create_repo.")
                }
                let fullName = repo["full_name"] as? String ?? name
                let htmlURL = repo["html_url"] as? String ?? ""
                let cloneURL = repo["clone_url"] as? String ?? ""
                let isPrivate = (repo["private"] as? Bool) == true
                return scrubbedOutcome(
                    """
                    Created GitHub repository '\(fullName)':
                    - visibility: \(isPrivate ? "private" : "public")
                    - html_url: \(htmlURL)
                    - clone_url: \(cloneURL)
                    """
                )
            }

        case "list_prs":
            guard let (owner, repo) = resolveOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            let state = normalizedIssueState(args["state"]?.stringValue)
            let limit = min(max(1, args["limit"]?.intValue ?? 20), 50)
            return await performGitHubJSON(
                gh: gh,
                method: "GET",
                path: "/repos/\(owner)/\(repo)/pulls?state=\(state)&per_page=\(limit)",
                context: "list_prs '\(owner)/\(repo)'"
            ) { parsed in
                guard let prs = parsed as? [[String: Any]] else {
                    return errorOutcome("Unexpected response format for list_prs.")
                }
                if prs.isEmpty {
                    return scrubbedOutcome("No \(state) pull requests found in \(owner)/\(repo).")
                }
                var lines: [String] = ["Pull Requests in \(owner)/\(repo) (state=\(state), \(prs.count)):"]
                for pr in prs {
                    let num = pr["number"] as? Int ?? 0
                    let title = pr["title"] as? String ?? "(untitled)"
                    let prState = pr["state"] as? String ?? state
                    let draft = (pr["draft"] as? Bool) == true ? " [draft]" : ""
                    let user = (pr["user"] as? [String: Any])?["login"] as? String ?? "unknown"
                    let head = ((pr["head"] as? [String: Any])?["ref"] as? String) ?? "?"
                    let base = ((pr["base"] as? [String: Any])?["ref"] as? String) ?? "?"
                    let url = pr["html_url"] as? String ?? ""
                    lines.append("- #\(num) \(title)\(draft) [\(prState)] by @\(user) (\(head) -> \(base))")
                    if !url.isEmpty {
                        lines.append("  url: \(url)")
                    }
                }
                return scrubbedOutcome(lines.joined(separator: "\n"))
            }

        case "create_pr":
            guard args["confirm"]?.boolValue == true else {
                return errorOutcome("Creating a GitHub pull request requires explicit confirm=true.")
            }
            guard let (owner, repo) = resolveOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            let title = trimmedArg(args, "title")
            let head = trimmedArg(args, "head")
            let baseRaw = trimmedArg(args, "base")
            let base = baseRaw.isEmpty ? "main" : baseRaw
            guard !title.isEmpty else {
                return errorOutcome("Missing required parameter 'title' for github_manage(action: 'create_pr').")
            }
            guard !head.isEmpty else {
                return errorOutcome("Missing required parameter 'head' for github_manage(action: 'create_pr').")
            }
            var body: [String: Any] = [
                "title": title,
                "head": head,
                "base": base,
                "draft": args["draft"]?.boolValue ?? false
            ]
            if let prBody = args["body"]?.stringValue {
                body["body"] = prBody
            }
            progressHandler?("Creating Pull Request…", "\(owner)/\(repo)")
            return await performGitHubJSON(
                gh: gh,
                method: "POST",
                path: "/repos/\(owner)/\(repo)/pulls",
                body: body,
                context: "create_pr '\(owner)/\(repo)'"
            ) { parsed in
                guard let pr = parsed as? [String: Any] else {
                    return errorOutcome("Unexpected response format for create_pr.")
                }
                let num = pr["number"] as? Int ?? 0
                let htmlURL = pr["html_url"] as? String ?? ""
                return scrubbedOutcome(
                    """
                    Created Pull Request #\(num) in \(owner)/\(repo):
                    - title: \(title)
                    - branch: \(head) -> \(base)
                    - url: \(htmlURL)
                    """
                )
            }

        case "list_issues":
            guard let (owner, repo) = resolveOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            let state = normalizedIssueState(args["state"]?.stringValue)
            let limit = min(max(1, args["limit"]?.intValue ?? 20), 50)
            return await performGitHubJSON(
                gh: gh,
                method: "GET",
                path: "/repos/\(owner)/\(repo)/issues?state=\(state)&per_page=\(limit)",
                context: "list_issues '\(owner)/\(repo)'"
            ) { parsed in
                guard let items = parsed as? [[String: Any]] else {
                    return errorOutcome("Unexpected response format for list_issues.")
                }
                if items.isEmpty {
                    return scrubbedOutcome("No \(state) issues found in \(owner)/\(repo).")
                }
                var lines: [String] = ["Issues in \(owner)/\(repo) (state=\(state), \(items.count)):"]
                for item in items {
                    let num = item["number"] as? Int ?? 0
                    let title = item["title"] as? String ?? "(untitled)"
                    let itemState = item["state"] as? String ?? state
                    let isPR = item["pull_request"] != nil
                    let user = (item["user"] as? [String: Any])?["login"] as? String ?? "unknown"
                    let labels = (item["labels"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
                    let url = item["html_url"] as? String ?? ""
                    let kindTag = isPR ? " [PR]" : ""
                    let labelText = labels.isEmpty ? "" : " labels=\(labels.joined(separator: ","))"
                    lines.append("- #\(num) \(title)\(kindTag) [\(itemState)] by @\(user)\(labelText)")
                    if !url.isEmpty {
                        lines.append("  url: \(url)")
                    }
                }
                return scrubbedOutcome(lines.joined(separator: "\n"))
            }

        case "create_issue":
            guard let (owner, repo) = resolveOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            let title = trimmedArg(args, "title")
            guard !title.isEmpty else {
                return errorOutcome("Missing required parameter 'title' for github_manage(action: 'create_issue').")
            }
            var body: [String: Any] = ["title": title]
            if let issueBody = args["body"]?.stringValue {
                body["body"] = issueBody
            }
            if let labels = args["labels"]?.arrayValue?.compactMap(\.stringValue), !labels.isEmpty {
                body["labels"] = labels
            }
            progressHandler?("Creating GitHub issue…", "\(owner)/\(repo)")
            return await performGitHubJSON(
                gh: gh,
                method: "POST",
                path: "/repos/\(owner)/\(repo)/issues",
                body: body,
                context: "create_issue '\(owner)/\(repo)'"
            ) { parsed in
                guard let issue = parsed as? [String: Any] else {
                    return errorOutcome("Unexpected response format for create_issue.")
                }
                let num = issue["number"] as? Int ?? 0
                let htmlURL = issue["html_url"] as? String ?? ""
                return scrubbedOutcome(
                    """
                    Created Issue #\(num) in \(owner)/\(repo):
                    - title: \(title)
                    - url: \(htmlURL)
                    """
                )
            }

        case "list_workflows":
            guard let (owner, repo) = resolveOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            let limit = min(max(1, args["limit"]?.intValue ?? 20), 50)
            return await performGitHubJSON(
                gh: gh,
                method: "GET",
                path: "/repos/\(owner)/\(repo)/actions/workflows?per_page=\(limit)",
                context: "list_workflows '\(owner)/\(repo)'"
            ) { parsed in
                guard let root = parsed as? [String: Any],
                      let workflows = root["workflows"] as? [[String: Any]] else {
                    return errorOutcome("Unexpected response format for list_workflows.")
                }
                if workflows.isEmpty {
                    return scrubbedOutcome("No GitHub Actions workflows found in \(owner)/\(repo).")
                }
                var lines: [String] = ["GitHub Actions Workflows in \(owner)/\(repo) (\(workflows.count)):"]
                for wf in workflows {
                    let id = (wf["id"] as? NSNumber)?.int64Value ?? 0
                    let name = wf["name"] as? String ?? "(unnamed)"
                    let path = wf["path"] as? String ?? ""
                    let state = wf["state"] as? String ?? ""
                    lines.append("- \(name) (id=\(id), state=\(state)) | \(path)")
                }
                return scrubbedOutcome(lines.joined(separator: "\n"))
            }

        case "dispatch_workflow":
            guard args["confirm"]?.boolValue == true else {
                return errorOutcome("Dispatching a GitHub Actions workflow requires explicit confirm=true.")
            }
            guard let (owner, repo) = resolveOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            let workflowID = trimmedArg(args, "workflow_id")
            let ref = trimmedArg(args, "ref")
            guard !workflowID.isEmpty, isSafeGitHubPathSegment(workflowID) else {
                return errorOutcome("Missing or invalid 'workflow_id' for github_manage(action: 'dispatch_workflow').")
            }
            guard !ref.isEmpty else {
                return errorOutcome("Missing required parameter 'ref' for github_manage(action: 'dispatch_workflow').")
            }
            var body: [String: Any] = ["ref": ref]
            if let inputsObj = args["inputs"]?.objectValue {
                body["inputs"] = jsonValueToAny(.object(inputsObj))
            }
            progressHandler?("Dispatching workflow…", "\(owner)/\(repo) (\(workflowID))")
            do {
                let (statusCode, data) = try await gh.apiRequest(
                    method: "POST",
                    path: "/repos/\(owner)/\(repo)/actions/workflows/\(workflowID)/dispatches",
                    body: body
                )
                guard (200...299).contains(statusCode) else {
                    return formatGitHubAPIError(statusCode: statusCode, data: data, context: "dispatch_workflow '\(owner)/\(repo)/\(workflowID)'")
                }
                return scrubbedOutcome(
                    """
                    Dispatched GitHub Actions workflow '\(workflowID)' in \(owner)/\(repo):
                    - ref: \(ref)
                    - http_status: \(statusCode)
                    """
                )
            } catch {
                return errorOutcome("github_manage(dispatch_workflow) failed: \(error.localizedDescription)")
            }

        case "list_releases":
            guard let (owner, repo) = resolveOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            let limit = min(max(1, args["limit"]?.intValue ?? 10), 30)
            return await performGitHubJSON(
                gh: gh,
                method: "GET",
                path: "/repos/\(owner)/\(repo)/releases?per_page=\(limit)",
                context: "list_releases '\(owner)/\(repo)'"
            ) { parsed in
                guard let releases = parsed as? [[String: Any]] else {
                    return errorOutcome("Unexpected response format for list_releases.")
                }
                if releases.isEmpty {
                    return scrubbedOutcome("No releases found for \(owner)/\(repo).")
                }
                var lines: [String] = ["GitHub Releases for \(owner)/\(repo) (\(releases.count)):"]
                for release in releases {
                    let tag = release["tag_name"] as? String ?? "(untagged)"
                    let name = (release["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let publishedAt = release["published_at"] as? String ?? ""
                    let draft = (release["draft"] as? Bool) == true
                    let prerelease = (release["prerelease"] as? Bool) == true
                    var flags: [String] = []
                    if draft { flags.append("draft") }
                    if prerelease { flags.append("prerelease") }
                    let flagStr = flags.isEmpty ? "" : " [\(flags.joined(separator: ", "))]"
                    let titleStr = (!name.isEmpty && name != tag) ? " — \(name)" : ""
                    lines.append("- \(tag)\(titleStr)\(flagStr) | published=\(publishedAt)")
                    let assets = release["assets"] as? [[String: Any]] ?? []
                    for asset in assets {
                        let assetName = asset["name"] as? String ?? "(unnamed)"
                        let size = (asset["size"] as? NSNumber)?.int64Value ?? 0
                        let dlURL = asset["browser_download_url"] as? String ?? ""
                        lines.append("  • \(assetName) (\(formatBytes(size))) | \(dlURL)")
                    }
                }
                return scrubbedOutcome(lines.joined(separator: "\n"))
            }

        case "api_get":
            let apiPath = trimmedArg(args, "path")
            guard isValidGitHubAPIPath(apiPath) else {
                return errorOutcome("Invalid 'path' for github_manage(action: 'api_get'). Must start with '/' on api.github.com (no '//', whitespace, or '..').")
            }
            do {
                let (statusCode, data) = try await gh.apiRequest(method: "GET", path: apiPath, body: nil)
                guard (200...299).contains(statusCode) else {
                    return formatGitHubAPIError(statusCode: statusCode, data: data, context: "api_get '\(apiPath)'")
                }
                let formatted: String
                if let obj = try? JSONSerialization.jsonObject(with: data),
                   let prettyData = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
                   let prettyStr = String(data: prettyData, encoding: .utf8) {
                    formatted = prettyStr
                } else {
                    formatted = String(decoding: data, as: UTF8.self)
                }
                let scrubbed = LCAgentKeychain.scrubSecrets(from: formatted)
                let (clipped, truncated) = truncateCharacters(scrubbed, limit: maxGitHubBodyChars)
                var out = "GET https://api.github.com\(apiPath) (HTTP \(statusCode)):\n\n\(clipped)"
                if truncated {
                    out += "\n… [truncated to \(maxGitHubBodyChars) chars of \(scrubbed.count) chars]"
                }
                return LCAgentToolExecutionOutcome(content: out)
            } catch {
                return errorOutcome("github_manage(api_get) failed: \(error.localizedDescription)")
            }

        case "set_token":
            let rawToken = args["token"]?.stringValue ?? ""
            let cleanedToken = LCAgentKeychain.sanitizeSecret(rawToken)
            guard !cleanedToken.isEmpty else {
                return errorOutcome("Missing required parameter 'token' for github_manage(action: 'set_token').")
            }
            progressHandler?("Verifying GitHub token…", "api.github.com")
            do {
                let profile = try await gh.savePersonalAccessToken(cleanedToken)
                var lines: [String] = [
                    "Saved GitHub Personal Access Token to Keychain and verified authentication:",
                    "- authenticated: \(gh.isAuthenticated)",
                    "- auth_method: \(gh.authMethod)",
                    "- login: @\(profile.login)"
                ]
                if let name = profile.name, !name.isEmpty {
                    lines.append("- name: \(name)")
                }
                if let masked = LCAgentKeychain.maskedGitHubTokenPreview() {
                    lines.append("- token_preview: \(masked)")
                }
                lines.append("- scopes: \(gh.tokenScopes.isEmpty ? "(none / fine-grained token)" : gh.tokenScopes.joined(separator: ", "))")
                lines.append("- linux_bridge: synced (GH_TOKEN, GITHUB_TOKEN, and git credential helper updated)")
                return scrubbedOutcome(lines.joined(separator: "\n"))
            } catch {
                var detail = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
                detail = detail.replacingOccurrences(of: cleanedToken, with: "[REDACTED]")
                if !rawToken.isEmpty {
                    detail = detail.replacingOccurrences(of: rawToken, with: "[REDACTED]")
                }
                return LCAgentToolExecutionOutcome(
                    content: "Failed to save/verify GitHub token: \(detail)",
                    isError: true
                )
            }

        case "sign_out":
            guard args["confirm"]?.boolValue == true else {
                return errorOutcome("Signing out of GitHub removes the stored Keychain token and requires explicit confirm=true.")
            }
            let previousLogin = gh.profile?.login
            gh.signOut()
            var lines: [String] = [
                "Signed out of GitHub:",
                "- authenticated: \(gh.isAuthenticated)",
                "- keychain_token_deleted: true",
                "- linux_bridge: cleared"
            ]
            if let previousLogin, !previousLogin.isEmpty {
                lines.append("- previous_account: @\(previousLogin)")
            }
            return scrubbedOutcome(lines.joined(separator: "\n"))

        case "set_oauth_client_id":
            guard let rawClientId = args["client_id"]?.stringValue else {
                return errorOutcome("Missing required parameter 'client_id' for github_manage(action: 'set_oauth_client_id'). Pass an empty string to clear.")
            }
            let trimmedClientId = rawClientId.trimmingCharacters(in: .whitespacesAndNewlines)
            gh.customOAuthClientID = trimmedClientId
            if trimmedClientId.isEmpty {
                return scrubbedOutcome("Cleared custom GitHub OAuth App Client ID.")
            }
            return scrubbedOutcome(
                """
                Updated GitHub OAuth App Client ID:
                - oauth_client_id: \(trimmedClientId)
                - persisted: true
                """
            )

        default:
            return errorOutcome("Unknown github_manage action '\(action)'. Allowed: status, set_token, sign_out, set_oauth_client_id, list_repos, create_repo, list_prs, create_pr, list_issues, create_issue, list_workflows, dispatch_workflow, list_releases, api_get.")
        }
    }

    @MainActor
    private static func performGitHubJSON(
        gh: LCLinuxGitHubService,
        method: String,
        path: String,
        body: [String: Any]? = nil,
        context: String,
        format: (Any) -> LCAgentToolExecutionOutcome
    ) async -> LCAgentToolExecutionOutcome {
        do {
            let (statusCode, data) = try await gh.apiRequest(method: method, path: path, body: body)
            guard (200...299).contains(statusCode) else {
                return formatGitHubAPIError(statusCode: statusCode, data: data, context: context)
            }
            let parsed = try JSONSerialization.jsonObject(with: data)
            return format(parsed)
        } catch {
            return errorOutcome("github_manage(\(context)) failed: \(error.localizedDescription)")
        }
    }

    private static func formatGitHubAPIError(
        statusCode: Int,
        data: Data,
        context: String
    ) -> LCAgentToolExecutionOutcome {
        var parts = ["GitHub API error (HTTP \(statusCode)) for \(context)"]
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let message = obj["message"] as? String, !message.isEmpty {
                parts.append(message)
            }
            if let errors = obj["errors"] as? [[String: Any]] {
                let details = errors.compactMap { $0["message"] as? String ?? $0["code"] as? String }
                if !details.isEmpty {
                    parts.append(details.joined(separator: "; "))
                }
            }
        }
        return errorOutcome(parts.joined(separator: " — "))
    }

    private static func resolveOwnerRepo(args: [String: LCJSONValue]) -> (String, String)? {
        let ownerArg = trimmedArg(args, "owner")
        let repoArg = trimmedArg(args, "repo")

        let owner: String
        let repo: String
        if ownerArg.isEmpty, repoArg.contains("/") {
            let parts = repoArg.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            owner = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            repo = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            owner = ownerArg
            repo = repoArg
        }

        guard isSafeGitHubPathSegment(owner), isSafeGitHubPathSegment(repo) else {
            return nil
        }
        return (owner, repo)
    }

    private static func isSafeGitHubPathSegment(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 128, value != ".", value != ".." else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func isValidGitHubAPIPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"),
              !path.hasPrefix("//"),
              !path.contains(".."),
              !path.contains("\0"),
              !path.contains(" "),
              !path.contains("\n"),
              !path.contains("\r"),
              !path.contains("\\") else {
            return false
        }
        return URL(string: "https://api.github.com\(path)")?.host?.lowercased() == "api.github.com"
    }

    private static func normalizedIssueState(_ raw: String?) -> String {
        switch (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "closed": return "closed"
        case "all": return "all"
        default: return "open"
        }
    }

    private static func jsonValueToAny(_ value: LCJSONValue) -> Any {
        switch value {
        case .null:
            return NSNull()
        case .bool(let b):
            return b
        case .int(let i):
            return i
        case .double(let d):
            return d
        case .string(let s):
            return s
        case .array(let arr):
            return arr.map { jsonValueToAny($0) }
        case .object(let dict):
            var result: [String: Any] = [:]
            result.reserveCapacity(dict.count)
            for (k, v) in dict {
                result[k] = jsonValueToAny(v)
            }
            return result
        }
    }
}
