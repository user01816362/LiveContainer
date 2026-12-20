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

import Foundation

enum LCAgentWebTools {
    static let defaultWebFetchMaxChars = 24_000
    static let maxWebFetchChars = 120_000
    static let maxWebFetchBytes = 4 * 1024 * 1024
    static let maxDownloadBytes: Int64 = 512 * 1024 * 1024
    static let maxGitHubReadFileChars = 48_000
    static let maxGitHubRawBytes = 512 * 1024
    static let maxHTMLParseChars = 512_000
    static let agentUserAgent = "LiveContainer-Agent"

    static let sensitiveRedirectHeadersLowercased: Set<String> = [
        "authorization",
        "x-subscription-token",
        "x-api-key",
        "cookie"
    ]

    static let sensitiveRedirectHeaderNames: [String] = [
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

    static let blockedMetadataHosts: Set<String> = [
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

    // MARK: - Path Safety Helpers

    static func resolveSafeDownloadDestination(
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

    // MARK: - Content Formatting & HTML Stripping

    static func formatFetchedBody(data: Data, contentType: String) -> String {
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

    static func decodeHTMLEntities(_ text: String) -> String {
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

    static func looksBinary(_ data: Data) -> Bool {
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

    static func sanitizeHeaderValue(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func truncateCharacters(_ text: String, limit: Int) -> (String, Bool) {
        guard text.count > limit else { return (text, false) }
        return (String(text.prefix(limit)), true)
    }

    static func scrubbedOutcome(_ text: String, isError: Bool = false) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(
            content: LCAgentKeychain.scrubSecrets(from: text),
            isError: isError
        )
    }

    static func trimmedArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    static func errorOutcome(_ message: String) -> LCAgentToolExecutionOutcome {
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
