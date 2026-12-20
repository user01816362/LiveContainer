//
//  LCAgentWebTools+SearchProviders.swift
//  LiveContainerSwiftUI
//
//  Live web search providers (`web_search`): DuckDuckGo zero-key default,
//  Wikipedia/StackOverflow fallback, and optional Brave, Tavily, Exa, Serper,
//  and SearXNG providers.
//

import Foundation

extension LCAgentWebTools {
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
}
