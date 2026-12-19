//
//  LCAgentWebTools.swift
//  LiveContainerSwiftUI
//
//  Safe, sandboxed web, GitHub API, and streaming file download tools for the
//  on-device LiveContainer AI Agent:
//  - `web_search`: Live internet search (DuckDuckGo zero-key default with automatic
//    Wikipedia/StackOverflow fallback, plus optional Brave, Tavily, Exa, Serper,
//    and self-hosted SearXNG providers configured in Agent Settings).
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
    private static let maxHTMLParseChars = 512_000
    private static let agentUserAgent = "LiveContainer-Agent"

    private static let sensitiveRedirectHeadersLowercased: Set<String> = [
        "authorization",
        "x-subscription-token",
        "x-api-key",
        "cookie"
    ]

    private static let sensitiveRedirectHeaderNames: [String] = [
        "Authorization",
        "X-Subscription-Token",
        "x-api-key",
        "X-API-KEY",
        "Cookie"
    ]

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
        webSearchDefinition,
        webFetchDefinition,
        githubSearchDefinition,
        downloadFileDefinition
    ]

    private static let webSearchDefinition = LCAgentToolDefinition(
        name: "web_search",
        description: "Search the live internet and return ranked titles, URLs, and snippets. Works immediately out of the box via DuckDuckGo (with automatic Wikipedia & StackOverflow fallback), or uses Brave, Tavily, Exa, Serper, or self-hosted SearXNG when configured in Agent Settings.",
        inputSchema: schema(
            properties: [
                "query": prop("string", "Search query to look up on the live web."),
                "max_results": prop("integer", "Maximum number of search results to return (default 6, max 15)."),
                "domain": prop("string", "Optional domain filter (e.g. 'developer.apple.com', 'docs.python.org', or 'github.com').")
            ],
            required: ["query"]
        )
    )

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
        case "web_search":
            return await executeWebSearch(args: args)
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

    // MARK: - 0. web_search

    private struct WebSearchResultItem: Sendable {
        let title: String
        let url: String
        let snippet: String
    }

    static func executeWebSearch(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let query = trimmedArg(args, "query")
        guard !query.isEmpty else {
            return errorOutcome("Missing required parameter 'query'.")
        }
        let config = await MainActor.run { LCMCPClientManager.shared.webSearchConfig }
        let requestedMax = args["max_results"]?.intValue ?? config.defaultMaxResults
        let maxResults = min(max(1, requestedMax), 15)
        let domain = trimmedArg(args, "domain")
        return await performWebSearch(
            query: query,
            maxResults: maxResults,
            domain: domain.isEmpty ? nil : domain,
            configOverride: config,
            apiKeyOverride: nil
        )
    }

    static func performWebSearch(
        query: String,
        maxResults: Int = 6,
        domain: String? = nil,
        configOverride: LCWebSearchConfig? = nil,
        apiKeyOverride: String? = nil
    ) async -> LCAgentToolExecutionOutcome {
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuery.isEmpty else {
            return errorOutcome("Search query must not be empty.")
        }

        let config: LCWebSearchConfig
        if let configOverride {
            config = configOverride
        } else {
            config = await MainActor.run { LCMCPClientManager.shared.webSearchConfig }
        }
        let limit = min(max(1, maxResults), 15)
        let cleanDomain = normalizeSearchDomain(domain)
        let effectiveQuery: String = {
            if let cleanDomain, !cleanQuery.lowercased().contains("site:\(cleanDomain.lowercased())") {
                return "site:\(cleanDomain) \(cleanQuery)"
            }
            return cleanQuery
        }()

        let resolvedKey: String? = {
            if let apiKeyOverride {
                let cleaned = LCAgentKeychain.sanitizeSecret(apiKeyOverride)
                if !cleaned.isEmpty { return cleaned }
            }
            return LCAgentKeychain.loadWebSearchAPIKey(for: config.provider)
        }()

        switch config.provider {
        case .duckDuckGo:
            return await searchViaDuckDuckGo(
                query: cleanQuery,
                effectiveQuery: effectiveQuery,
                maxResults: limit
            )
        case .brave:
            guard let apiKey = resolvedKey, !apiKey.isEmpty else {
                return errorOutcome("Missing Brave Search API key. Add one in Agent Settings -> Web Search, or switch provider to DuckDuckGo.")
            }
            return await searchViaBrave(query: effectiveQuery, maxResults: limit, apiKey: apiKey)
        case .tavily:
            guard let apiKey = resolvedKey, !apiKey.isEmpty else {
                return errorOutcome("Missing Tavily API key. Add one in Agent Settings -> Web Search, or switch provider to DuckDuckGo.")
            }
            return await searchViaTavily(query: cleanQuery, domain: cleanDomain, maxResults: limit, apiKey: apiKey)
        case .exa:
            guard let apiKey = resolvedKey, !apiKey.isEmpty else {
                return errorOutcome("Missing Exa API key. Add one in Agent Settings -> Web Search, or switch provider to DuckDuckGo.")
            }
            return await searchViaExa(query: cleanQuery, domain: cleanDomain, maxResults: limit, apiKey: apiKey)
        case .serper:
            guard let apiKey = resolvedKey, !apiKey.isEmpty else {
                return errorOutcome("Missing Serper API key. Add one in Agent Settings -> Web Search, or switch provider to DuckDuckGo.")
            }
            return await searchViaSerper(query: effectiveQuery, maxResults: limit, apiKey: apiKey)
        case .searxng:
            return await searchViaSearXNG(
                baseURLString: config.customBaseURL,
                query: effectiveQuery,
                maxResults: limit,
                apiKey: resolvedKey
            )
        }
    }

    private static func normalizeSearchDomain(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.lowercased().hasPrefix("https://") {
            s = String(s.dropFirst(8))
        } else if s.lowercased().hasPrefix("http://") {
            s = String(s.dropFirst(7))
        }
        if let slash = s.firstIndex(of: "/") {
            s = String(s[..<slash])
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return s.isEmpty ? nil : s
    }

    private static func formatWebSearchOutcome(
        providerLabel: String,
        query: String,
        items: [WebSearchResultItem],
        answerBox: String? = nil,
        note: String? = nil
    ) -> LCAgentToolExecutionOutcome {
        var lines: [String] = [
            "Web Search (\(providerLabel)) for '\(query)' (\(items.count) result\(items.count == 1 ? "" : "s")):"
        ]
        if let note, !note.isEmpty {
            lines.append("Note: \(note)")
        }
        if let answerBox, !answerBox.isEmpty {
            lines.append("")
            lines.append("Summary: \(truncateCharacters(answerBox, limit: 800).0)")
        }
        if items.isEmpty {
            lines.append("No results found.")
        } else {
            lines.append("")
            for (idx, item) in items.enumerated() {
                lines.append("\(idx + 1). \(item.title)")
                lines.append("   URL: \(item.url)")
                if !item.snippet.isEmpty {
                    lines.append("   \(truncateCharacters(item.snippet, limit: 360).0)")
                }
            }
        }
        return scrubbedOutcome(lines.joined(separator: "\n"))
    }

    // MARK: DuckDuckGo (Zero-Key Default + Automatic Wikipedia / StackOverflow Fallback)

    private static let browserSearchUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.4 Mobile/15E148 Safari/604.1"

    private static func searchViaDuckDuckGo(
        query: String,
        effectiveQuery: String,
        maxResults: Int
    ) async -> LCAgentToolExecutionOutcome {
        var ddgErrorNote: String? = nil

        // 1. Primary: DuckDuckGo HTML endpoint
        if var comps = URLComponents(string: "https://html.duckduckgo.com/html/") {
            comps.queryItems = [URLQueryItem(name: "q", value: effectiveQuery)]
            if let url = comps.url {
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.timeoutInterval = 20
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.setValue(browserSearchUserAgent, forHTTPHeaderField: "User-Agent")
                request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
                request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

                do {
                    let fetched = try await performCappedFetch(request: request, maxBytes: 1_500_000)
                    if (200...299).contains(fetched.httpResponse.statusCode),
                       let html = String(data: fetched.data, encoding: .utf8) ?? String(data: fetched.data, encoding: .isoLatin1) {
                        let parsed = parseDuckDuckGoHTMLResults(html: html, limit: maxResults)
                        if !parsed.isEmpty {
                            return formatWebSearchOutcome(
                                providerLabel: "DuckDuckGo",
                                query: effectiveQuery,
                                items: parsed
                            )
                        }
                    } else {
                        ddgErrorNote = "DuckDuckGo HTML returned HTTP \(fetched.httpResponse.statusCode)"
                    }
                } catch {
                    ddgErrorNote = error.localizedDescription
                }
            }
        }

        // 2. Secondary: DuckDuckGo Lite endpoint
        if var comps = URLComponents(string: "https://lite.duckduckgo.com/lite/") {
            comps.queryItems = [URLQueryItem(name: "q", value: effectiveQuery)]
            if let url = comps.url {
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.timeoutInterval = 18
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.setValue(browserSearchUserAgent, forHTTPHeaderField: "User-Agent")
                request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
                request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

                if let fetched = try? await performCappedFetch(request: request, maxBytes: 1_000_000),
                   (200...299).contains(fetched.httpResponse.statusCode),
                   let html = String(data: fetched.data, encoding: .utf8) ?? String(data: fetched.data, encoding: .isoLatin1) {
                    let parsed = parseDuckDuckGoLiteResults(html: html, limit: maxResults)
                    if !parsed.isEmpty {
                        return formatWebSearchOutcome(
                            providerLabel: "DuckDuckGo Lite",
                            query: effectiveQuery,
                            items: parsed
                        )
                    }
                }
            }
        }

        // 3. Automatic fallback: Wikipedia + StackOverflow public search APIs
        let fallbackItems = await searchWikipediaAndStackOverflowFallback(query: query, maxResults: maxResults)
        if !fallbackItems.isEmpty {
            let reason = ddgErrorNote.map { "DuckDuckGo returned no results (\($0)); fell back to Wikipedia & StackOverflow APIs." }
                ?? "DuckDuckGo returned no results or rate-limited; fell back to Wikipedia & StackOverflow APIs."
            return formatWebSearchOutcome(
                providerLabel: "Wikipedia + StackOverflow Fallback",
                query: query,
                items: fallbackItems,
                note: reason
            )
        }

        if let ddgErrorNote {
            return errorOutcome("web_search (DuckDuckGo) failed and fallback returned no results: \(LCAgentKeychain.scrubSecrets(from: ddgErrorNote))")
        }
        return formatWebSearchOutcome(
            providerLabel: "DuckDuckGo",
            query: effectiveQuery,
            items: [],
            note: "No results matched your query. Try simpler keywords or configure Brave/Tavily/Exa/Serper in Agent Settings."
        )
    }

    private static func parseDuckDuckGoHTMLResults(html: String, limit: Int) -> [WebSearchResultItem] {
        let html = String(html.prefix(maxHTMLParseChars))
        // DuckDuckGo HTML renders <a rel="nofollow" class="result__a" href="...">Title</a>
        // followed by <a class="result__snippet" ...>Snippet</a> or <div class="result__snippet">Snippet</div>.
        let linkPattern = #"<a[^>]*class="[^"]*result__a[^"]*"[^>]*href="([^"]+)"[^>]*>([\s\S]*?)</a>"#
        let snippetPattern = #"<(?:a|div|span)[^>]*class="[^"]*result__snippet[^"]*"[^>]*>([\s\S]*?)</(?:a|div|span)>"#

        guard let linkRegex = try? NSRegularExpression(pattern: linkPattern, options: [.caseInsensitive]) else {
            return []
        }
        let snippetRegex = try? NSRegularExpression(pattern: snippetPattern, options: [.caseInsensitive])
        let fullRange = NSRange(html.startIndex..., in: html)
        let linkMatches = linkRegex.matches(in: html, range: fullRange)
        let snippetMatches = snippetRegex?.matches(in: html, range: fullRange) ?? []

        var items: [WebSearchResultItem] = []
        var seenURLs: Set<String> = []

        for (index, match) in linkMatches.enumerated() {
            guard items.count < limit,
                  let hrefRange = Range(match.range(at: 1), in: html),
                  let titleRange = Range(match.range(at: 2), in: html) else {
                continue
            }
            let rawHref = decodeHTMLEntities(String(html[hrefRange]))
            let resolvedURL = unwrapDuckDuckGoURL(rawHref)
            guard !resolvedURL.isEmpty,
                  !resolvedURL.contains("duckduckgo.com/y.js"),
                  !seenURLs.contains(resolvedURL) else {
                continue
            }
            seenURLs.insert(resolvedURL)

            let title = cleanInlineHTMLText(String(html[titleRange]))
            guard !title.isEmpty else { continue }

            var snippet = ""
            if index < snippetMatches.count,
               let snipRange = Range(snippetMatches[index].range(at: 1), in: html) {
                snippet = cleanInlineHTMLText(String(html[snipRange]))
            }
            items.append(WebSearchResultItem(title: title, url: resolvedURL, snippet: snippet))
        }
        return items
    }

    private static func parseDuckDuckGoLiteResults(html: String, limit: Int) -> [WebSearchResultItem] {
        let html = String(html.prefix(maxHTMLParseChars))
        let linkPattern = #"<a[^>]*class="[^"]*result-link[^"]*"[^>]*href="([^"]+)"[^>]*>([\s\S]*?)</a>"#
        let snippetPattern = #"<td[^>]*class="[^"]*result-snippet[^"]*"[^>]*>([\s\S]*?)</td>"#

        guard let linkRegex = try? NSRegularExpression(pattern: linkPattern, options: [.caseInsensitive]) else {
            return []
        }
        let snippetRegex = try? NSRegularExpression(pattern: snippetPattern, options: [.caseInsensitive])
        let fullRange = NSRange(html.startIndex..., in: html)
        let linkMatches = linkRegex.matches(in: html, range: fullRange)
        let snippetMatches = snippetRegex?.matches(in: html, range: fullRange) ?? []

        var items: [WebSearchResultItem] = []
        var seenURLs: Set<String> = []

        for (index, match) in linkMatches.enumerated() {
            guard items.count < limit,
                  let hrefRange = Range(match.range(at: 1), in: html),
                  let titleRange = Range(match.range(at: 2), in: html) else {
                continue
            }
            let rawHref = decodeHTMLEntities(String(html[hrefRange]))
            let resolvedURL = unwrapDuckDuckGoURL(rawHref)
            guard !resolvedURL.isEmpty, !seenURLs.contains(resolvedURL) else { continue }
            seenURLs.insert(resolvedURL)

            let title = cleanInlineHTMLText(String(html[titleRange]))
            guard !title.isEmpty else { continue }

            var snippet = ""
            if index < snippetMatches.count,
               let snipRange = Range(snippetMatches[index].range(at: 1), in: html) {
                snippet = cleanInlineHTMLText(String(html[snipRange]))
            }
            items.append(WebSearchResultItem(title: title, url: resolvedURL, snippet: snippet))
        }
        return items
    }

    private static func unwrapDuckDuckGoURL(_ raw: String) -> String {
        var href = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if href.hasPrefix("//") {
            href = "https:" + href
        } else if href.hasPrefix("/") {
            href = "https://duckduckgo.com" + href
        }
        if let comps = URLComponents(string: href),
           let uddg = comps.queryItems?.first(where: { $0.name == "uddg" })?.value,
           !uddg.isEmpty {
            return uddg
        }
        return href
    }

    private static func cleanInlineHTMLText(_ raw: String) -> String {
        let stripped = raw.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        return decodeHTMLEntities(stripped)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func searchWikipediaAndStackOverflowFallback(
        query: String,
        maxResults: Int
    ) async -> [WebSearchResultItem] {
        let halfLimit = max(1, (maxResults + 1) / 2)

        async let wikiResults: [WebSearchResultItem] = {
            guard var comps = URLComponents(string: "https://en.wikipedia.org/w/api.php") else { return [] }
            comps.queryItems = [
                URLQueryItem(name: "action", value: "query"),
                URLQueryItem(name: "list", value: "search"),
                URLQueryItem(name: "srsearch", value: query),
                URLQueryItem(name: "srlimit", value: String(halfLimit)),
                URLQueryItem(name: "format", value: "json")
            ]
            guard let url = comps.url else { return [] }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.timeoutInterval = 15
            req.setValue(agentUserAgent, forHTTPHeaderField: "User-Agent")
            guard let fetched = try? await performCappedFetch(request: req, maxBytes: 512_000),
                  (200...299).contains(fetched.httpResponse.statusCode),
                  let root = try? JSONSerialization.jsonObject(with: fetched.data) as? [String: Any],
                  let queryObj = root["query"] as? [String: Any],
                  let results = queryObj["search"] as? [[String: Any]] else {
                return []
            }
            return results.compactMap { entry in
                guard let title = entry["title"] as? String, !title.isEmpty else { return nil }
                let slug = title.replacingOccurrences(of: " ", with: "_")
                    .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? title
                let snippet = cleanInlineHTMLText((entry["snippet"] as? String) ?? "")
                return WebSearchResultItem(
                    title: "\(title) — Wikipedia",
                    url: "https://en.wikipedia.org/wiki/\(slug)",
                    snippet: snippet
                )
            }
        }()

        async let soResults: [WebSearchResultItem] = {
            guard var comps = URLComponents(string: "https://api.stackexchange.com/2.3/search/advanced") else { return [] }
            comps.queryItems = [
                URLQueryItem(name: "order", value: "desc"),
                URLQueryItem(name: "sort", value: "relevance"),
                URLQueryItem(name: "site", value: "stackoverflow"),
                URLQueryItem(name: "pagesize", value: String(halfLimit)),
                URLQueryItem(name: "q", value: query)
            ]
            guard let url = comps.url else { return [] }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.timeoutInterval = 15
            req.setValue(agentUserAgent, forHTTPHeaderField: "User-Agent")
            guard let fetched = try? await performCappedFetch(request: req, maxBytes: 512_000),
                  (200...299).contains(fetched.httpResponse.statusCode),
                  let root = try? JSONSerialization.jsonObject(with: fetched.data) as? [String: Any],
                  let items = root["items"] as? [[String: Any]] else {
                return []
            }
            return items.compactMap { entry in
                guard let title = entry["title"] as? String,
                      let link = entry["link"] as? String else { return nil }
                let tags = (entry["tags"] as? [String] ?? []).prefix(4).joined(separator: ", ")
                let score = entry["score"] as? Int ?? 0
                let isAnswered = (entry["is_answered"] as? Bool) == true
                let meta = "StackOverflow | score=\(score) | answered=\(isAnswered)\(tags.isEmpty ? "" : " | tags: \(tags)")"
                return WebSearchResultItem(
                    title: decodeHTMLEntities(title),
                    url: link,
                    snippet: meta
                )
            }
        }()

        let combined = await wikiResults + soResults
        return Array(combined.prefix(maxResults))
    }

    // MARK: Optional Keychain Search Providers (Brave / Tavily / Exa / Serper / SearXNG)

    private static func searchViaBrave(query: String, maxResults: Int, apiKey: String) async -> LCAgentToolExecutionOutcome {
        guard var comps = URLComponents(string: "https://api.search.brave.com/res/v1/web/search") else {
            return errorOutcome("Failed to construct Brave Search URL.")
        }
        comps.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "count", value: String(maxResults))
        ]
        guard let url = comps.url else {
            return errorOutcome("Failed to construct Brave Search URL.")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "X-Subscription-Token")
        request.setValue(agentUserAgent, forHTTPHeaderField: "User-Agent")

        do {
            let fetched = try await performCappedFetch(request: request, maxBytes: 2_000_000)
            guard (200...299).contains(fetched.httpResponse.statusCode) else {
                let body = String(data: fetched.data.prefix(300), encoding: .utf8) ?? ""
                return errorOutcome("Brave Search failed (HTTP \(fetched.httpResponse.statusCode)): \(LCAgentKeychain.scrubSecrets(from: body))")
            }
            guard let root = try JSONSerialization.jsonObject(with: fetched.data) as? [String: Any] else {
                return errorOutcome("Invalid JSON from Brave Search API.")
            }
            let webObj = root["web"] as? [String: Any]
            let results = webObj?["results"] as? [[String: Any]] ?? []
            let items: [WebSearchResultItem] = results.prefix(maxResults).compactMap { entry in
                guard let urlStr = entry["url"] as? String else { return nil }
                let title = cleanInlineHTMLText((entry["title"] as? String) ?? urlStr)
                let desc = cleanInlineHTMLText((entry["description"] as? String) ?? "")
                return WebSearchResultItem(title: title, url: urlStr, snippet: desc)
            }
            return formatWebSearchOutcome(providerLabel: "Brave Search", query: query, items: items)
        } catch {
            return errorOutcome("Brave Search failed: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    private static func searchViaTavily(
        query: String,
        domain: String?,
        maxResults: Int,
        apiKey: String
    ) async -> LCAgentToolExecutionOutcome {
        guard let url = URL(string: "https://api.tavily.com/search") else {
            return errorOutcome("Invalid Tavily URL.")
        }
        var payload: [String: Any] = [
            "api_key": apiKey,
            "query": query,
            "max_results": maxResults,
            "search_depth": "basic",
            "include_answer": true
        ]
        if let domain {
            payload["include_domains"] = [domain]
        }

        do {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 25
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.setValue(agentUserAgent, forHTTPHeaderField: "User-Agent")
            request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [])

            let fetched = try await performCappedFetch(request: request, maxBytes: 2_000_000)
            guard (200...299).contains(fetched.httpResponse.statusCode) else {
                let body = String(data: fetched.data.prefix(300), encoding: .utf8) ?? ""
                return errorOutcome("Tavily Search failed (HTTP \(fetched.httpResponse.statusCode)): \(LCAgentKeychain.scrubSecrets(from: body))")
            }
            guard let root = try JSONSerialization.jsonObject(with: fetched.data) as? [String: Any] else {
                return errorOutcome("Invalid JSON from Tavily API.")
            }
            let answer = (root["answer"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let results = root["results"] as? [[String: Any]] ?? []
            let items: [WebSearchResultItem] = results.prefix(maxResults).compactMap { entry in
                guard let urlStr = entry["url"] as? String else { return nil }
                let title = (entry["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? urlStr
                let content = (entry["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return WebSearchResultItem(title: title, url: urlStr, snippet: content)
            }
            return formatWebSearchOutcome(providerLabel: "Tavily", query: query, items: items, answerBox: answer)
        } catch {
            return errorOutcome("Tavily Search failed: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    private static func searchViaExa(
        query: String,
        domain: String?,
        maxResults: Int,
        apiKey: String
    ) async -> LCAgentToolExecutionOutcome {
        guard let url = URL(string: "https://api.exa.ai/search") else {
            return errorOutcome("Invalid Exa URL.")
        }
        var payload: [String: Any] = [
            "query": query,
            "numResults": maxResults,
            "contents": [
                "highlights": [
                    "numSentences": 3
                ]
            ]
        ]
        if let domain {
            payload["includeDomains"] = [domain]
        }

        do {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 25
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue(agentUserAgent, forHTTPHeaderField: "User-Agent")
            request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [])

            let fetched = try await performCappedFetch(request: request, maxBytes: 2_000_000)
            guard (200...299).contains(fetched.httpResponse.statusCode) else {
                let body = String(data: fetched.data.prefix(300), encoding: .utf8) ?? ""
                return errorOutcome("Exa Search failed (HTTP \(fetched.httpResponse.statusCode)): \(LCAgentKeychain.scrubSecrets(from: body))")
            }
            guard let root = try JSONSerialization.jsonObject(with: fetched.data) as? [String: Any] else {
                return errorOutcome("Invalid JSON from Exa API.")
            }
            let results = root["results"] as? [[String: Any]] ?? []
            let items: [WebSearchResultItem] = results.prefix(maxResults).compactMap { entry in
                guard let urlStr = entry["url"] as? String else { return nil }
                let title = (entry["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? urlStr
                let highlights = (entry["highlights"] as? [String])?.joined(separator: " … ")
                let text = (entry["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let snippet = highlights ?? text ?? ""
                return WebSearchResultItem(title: title, url: urlStr, snippet: snippet)
            }
            return formatWebSearchOutcome(providerLabel: "Exa", query: query, items: items)
        } catch {
            return errorOutcome("Exa Search failed: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    private static func searchViaSerper(query: String, maxResults: Int, apiKey: String) async -> LCAgentToolExecutionOutcome {
        guard let url = URL(string: "https://google.serper.dev/search") else {
            return errorOutcome("Invalid Serper URL.")
        }
        let payload: [String: Any] = [
            "q": query,
            "num": maxResults
        ]

        do {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(apiKey, forHTTPHeaderField: "X-API-KEY")
            request.setValue(agentUserAgent, forHTTPHeaderField: "User-Agent")
            request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [])

            let fetched = try await performCappedFetch(request: request, maxBytes: 2_000_000)
            guard (200...299).contains(fetched.httpResponse.statusCode) else {
                let body = String(data: fetched.data.prefix(300), encoding: .utf8) ?? ""
                return errorOutcome("Serper Search failed (HTTP \(fetched.httpResponse.statusCode)): \(LCAgentKeychain.scrubSecrets(from: body))")
            }
            guard let root = try JSONSerialization.jsonObject(with: fetched.data) as? [String: Any] else {
                return errorOutcome("Invalid JSON from Serper API.")
            }
            let answerBoxObj = root["answerBox"] as? [String: Any]
            let answerText = (answerBoxObj?["answer"] as? String) ?? (answerBoxObj?["snippet"] as? String)
            let organic = root["organic"] as? [[String: Any]] ?? []
            let items: [WebSearchResultItem] = organic.prefix(maxResults).compactMap { entry in
                guard let link = entry["link"] as? String else { return nil }
                let title = (entry["title"] as? String) ?? link
                let snippet = (entry["snippet"] as? String) ?? ""
                return WebSearchResultItem(title: title, url: link, snippet: snippet)
            }
            return formatWebSearchOutcome(providerLabel: "Serper (Google)", query: query, items: items, answerBox: answerText)
        } catch {
            return errorOutcome("Serper Search failed: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    private static func searchViaSearXNG(
        baseURLString: String,
        query: String,
        maxResults: Int,
        apiKey: String?
    ) async -> LCAgentToolExecutionOutcome {
        let trimmedBase = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty else {
            return errorOutcome("SearXNG Base URL is empty. Configure it in Agent Settings -> Web Search.")
        }

        let validatedBase: URL
        do {
            validatedBase = try validateSafeExternalURL(trimmedBase)
        } catch {
            return errorOutcome("Invalid SearXNG URL: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }

        guard var comps = URLComponents(url: validatedBase, resolvingAgainstBaseURL: false) else {
            return errorOutcome("Could not parse SearXNG URL.")
        }
        var path = comps.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        if !path.lowercased().hasSuffix("/search") {
            path += "/search"
        }
        comps.path = path
        var queryItems = comps.queryItems ?? []
        queryItems.removeAll { $0.name == "format" || $0.name == "q" }
        queryItems.append(URLQueryItem(name: "format", value: "json"))
        queryItems.append(URLQueryItem(name: "q", value: query))
        comps.queryItems = queryItems

        guard let finalURL = comps.url else {
            return errorOutcome("Could not construct SearXNG query URL.")
        }

        var request = URLRequest(url: finalURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(agentUserAgent, forHTTPHeaderField: "User-Agent")
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        do {
            let fetched = try await performCappedFetch(request: request, maxBytes: 2_000_000)
            guard (200...299).contains(fetched.httpResponse.statusCode) else {
                let body = String(data: fetched.data.prefix(300), encoding: .utf8) ?? ""
                return errorOutcome("SearXNG failed (HTTP \(fetched.httpResponse.statusCode)): \(LCAgentKeychain.scrubSecrets(from: body))")
            }
            guard let root = try JSONSerialization.jsonObject(with: fetched.data) as? [String: Any] else {
                return errorOutcome("Invalid JSON from SearXNG instance (ensure JSON format is enabled in settings.yml).")
            }
            let results = root["results"] as? [[String: Any]] ?? []
            let items: [WebSearchResultItem] = results.prefix(maxResults).compactMap { entry in
                guard let urlStr = entry["url"] as? String else { return nil }
                let title = cleanInlineHTMLText((entry["title"] as? String) ?? urlStr)
                let content = cleanInlineHTMLText((entry["content"] as? String) ?? "")
                return WebSearchResultItem(title: title, url: urlStr, snippet: content)
            }
            return formatWebSearchOutcome(providerLabel: "SearXNG", query: query, items: items)
        } catch {
            return errorOutcome("SearXNG Search failed: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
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

    private static func isSameOrigin(_ lhs: URL?, _ rhs: URL?) -> Bool {
        guard let lhs, let rhs,
              let lhsScheme = lhs.scheme?.lowercased(),
              let rhsScheme = rhs.scheme?.lowercased(),
              let lhsHost = lhs.host?.lowercased(),
              let rhsHost = rhs.host?.lowercased() else {
            return false
        }
        guard lhsScheme == rhsScheme, lhsHost == rhsHost else { return false }
        let lhsPort = lhs.port ?? (lhsScheme == "https" ? 443 : (lhsScheme == "http" ? 80 : nil))
        let rhsPort = rhs.port ?? (rhsScheme == "https" ? 443 : (rhsScheme == "http" ? 80 : nil))
        return lhsPort == rhsPort
    }

    private static func stripSensitiveHeaders(from request: inout URLRequest) {
        if let existing = request.allHTTPHeaderFields {
            for key in existing.keys where sensitiveRedirectHeadersLowercased.contains(key.lowercased()) {
                request.setValue(nil, forHTTPHeaderField: key)
            }
        }
        for header in sensitiveRedirectHeaderNames {
            request.setValue(nil, forHTTPHeaderField: header)
        }
    }

    private static func stripQueryString(from rawURL: String) -> String {
        if var comps = URLComponents(string: rawURL) {
            comps.query = nil
            comps.fragment = nil
            if let cleaned = comps.string, !cleaned.isEmpty {
                return cleaned
            }
        }
        if let qIdx = rawURL.firstIndex(of: "?") {
            return String(rawURL[..<qIdx])
        }
        return rawURL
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
                if customError == nil {
                    customError = LCAgentError.invalidEndpointURL("Redirect target URL is missing.")
                }
                lock.unlock()
                completionHandler(nil)
                return
            }
            do {
                _ = try LCAgentWebTools.validateSafeExternalURL(targetURL.absoluteString)
                var sanitizedRequest = request
                if !LCAgentWebTools.isSameOrigin(response.url, targetURL) {
                    LCAgentWebTools.stripSensitiveHeaders(from: &sanitizedRequest)
                }
                completionHandler(sanitizedRequest)
            } catch {
                lock.lock()
                if customError == nil {
                    customError = error
                }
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
            lock.lock()
            if customError != nil {
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                customError = LCAgentError.invalidEndpointURL("Received non-HTTP response.")
                lock.unlock()
                completionHandler(.cancel)
                return
            }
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
                if customError == nil {
                    customError = LCAgentError.invalidEndpointURL("Redirect target URL is missing.")
                }
                lock.unlock()
                completionHandler(nil)
                return
            }
            do {
                _ = try LCAgentWebTools.validateSafeExternalURL(targetURL.absoluteString)
                var sanitizedRequest = request
                if !LCAgentWebTools.isSameOrigin(response.url, targetURL) {
                    LCAgentWebTools.stripSensitiveHeaders(from: &sanitizedRequest)
                }
                completionHandler(sanitizedRequest)
            } catch {
                lock.lock()
                if customError == nil {
                    customError = error
                }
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
            lock.lock()
            if customError != nil {
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            lock.unlock()

            guard let http = response as? HTTPURLResponse else {
                lock.lock()
                if customError == nil {
                    customError = LCAgentError.invalidEndpointURL("Received non-HTTP response.")
                }
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            guard (200...299).contains(http.statusCode) else {
                lock.lock()
                if customError == nil {
                    customError = LCAgentError.invalidEndpointURL("Download failed with HTTP \(http.statusCode).")
                }
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            if http.expectedContentLength > maxBytes {
                lock.lock()
                if customError == nil {
                    customError = LCAgentError.invalidEndpointURL(
                        "Remote file size (\(LCAgentWebTools.formatBytes(http.expectedContentLength))) exceeds the 512 MB download limit."
                    )
                }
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
                if customError != nil {
                    lock.unlock()
                    try? handle.close()
                    completionHandler(.cancel)
                    return
                }
                fileHandle = handle
                httpResponse = http
                expectedBytes = http.expectedContentLength
                lock.unlock()
                completionHandler(.allow)
            } catch {
                lock.lock()
                if customError == nil {
                    customError = error
                }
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
        var working = String(html.prefix(maxHTMLParseChars))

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
        guard text.contains("&") else { return text }

        let namedEntities: [Substring: String] = [
            "nbsp": " ",
            "lt": "<",
            "gt": ">",
            "quot": "\"",
            "apos": "'",
            "mdash": "—",
            "ndash": "–",
            "hellip": "…",
            "copy": "©",
            "reg": "®",
            "amp": "&"
        ]

        var result = String()
        result.reserveCapacity(text.count)

        var idx = text.startIndex
        let end = text.endIndex

        while idx < end {
            guard let ampIdx = text[idx..<end].firstIndex(of: "&") else {
                result.append(contentsOf: text[idx..<end])
                break
            }

            if ampIdx > idx {
                result.append(contentsOf: text[idx..<ampIdx])
            }

            let afterAmp = text.index(after: ampIdx)
            let searchLimit = text.index(afterAmp, offsetBy: 14, limitedBy: end) ?? end
            if let semiIdx = text[afterAmp..<searchLimit].firstIndex(of: ";") {
                let token = text[afterAmp..<semiIdx]
                if token.hasPrefix("#") {
                    let digits = token.dropFirst()
                    let scalarVal: UInt32?
                    if digits.hasPrefix("x") || digits.hasPrefix("X") {
                        let hex = digits.dropFirst()
                        scalarVal = (!hex.isEmpty && hex.count <= 8) ? UInt32(hex, radix: 16) : nil
                    } else {
                        scalarVal = (!digits.isEmpty && digits.count <= 10) ? UInt32(digits, radix: 10) : nil
                    }
                    if let val = scalarVal, let scalar = UnicodeScalar(val) {
                        result.unicodeScalars.append(scalar)
                        idx = text.index(after: semiIdx)
                        continue
                    }
                } else if let replacement = namedEntities[token] {
                    result.append(replacement)
                    idx = text.index(after: semiIdx)
                    continue
                }
            }

            result.append("&")
            idx = afterAmp
        }

        return result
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
