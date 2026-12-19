//
//  LCAgentKeychain.swift
//  LiveContainerSwiftUI
//
//  Secure Keychain storage for provider API keys & OAuth tokens, secret scrubbing,
//  endpoint TLS/LAN validation, and RFC 7636 PKCE OAuth authenticator.
//

import Darwin
import Foundation
import Security
import CryptoKit
import AuthenticationServices

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Keychain & Secret Scrubbing

enum LCAgentKeychain {
    private static let apiKeyService = "com.livecontainer.studio.agent.apikeys"
    private static let oauthService = "com.livecontainer.studio.agent.oauth"
    private static let remoteBuilderService = "com.livecontainer.studio.remoteBuilder.tokens"
    private static let awsService = "com.livecontainer.studio.agent.aws"
    private static let githubService = "com.livecontainer.studio.github.tokens"
    private static let mcpService = "com.livecontainer.studio.agent.mcp"
    private static let webSearchService = "com.livecontainer.studio.agent.websearch"

    private static let githubTokenAccount = "github.accessToken"
    private static let githubRefreshTokenAccount = "github.refreshToken"

    private static let awsAccessKeyAccount = "aws.accessKeyID"
    private static let awsSecretKeyAccount = "aws.secretAccessKey"
    private static let awsSessionTokenAccount = "aws.sessionToken"

    private static let zeroWidthScalars: Set<Unicode.Scalar> = [
        "\u{200B}", // ZERO WIDTH SPACE
        "\u{200C}", // ZERO WIDTH NON-JOINER
        "\u{200D}", // ZERO WIDTH JOINER
        "\u{2060}", // WORD JOINER
        "\u{FEFF}"  // BYTE ORDER MARK / ZERO WIDTH NO-BREAK SPACE
    ]

    private static let forbiddenHeaderNames: Set<String> = [
        "host",
        "content-length",
        "transfer-encoding",
        "connection",
        "keep-alive",
        "upgrade",
        "te",
        "trailer",
        "proxy-connection"
    ]

    private static let validHTTPTokenScalars: CharacterSet = {
        var set = CharacterSet()
        set.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$%&'*+-.^_`|~")
        return set
    }()

    // MARK: - Secret & Header Sanitization

    /// Sanitizes an API key or auth token pasted by a user:
    /// removes zero-width Unicode chars, CR/LF/TAB and control chars, trims outer whitespace
    /// and matched surrounding quotes, and iteratively strips accidental pasted header prefixes.
    static func sanitizeSecret(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }

        var cleanedScalars = String.UnicodeScalarView()
        cleanedScalars.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            if zeroWidthScalars.contains(scalar) { continue }
            if scalar == "\r" || scalar == "\n" || scalar == "\t" { continue }
            if CharacterSet.controlCharacters.contains(scalar) { continue }
            cleanedScalars.append(scalar)
        }

        var value = String(cleanedScalars).trimmingCharacters(in: .whitespacesAndNewlines)

        func stripMatchedQuotes(_ text: String) -> String {
            var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
            while s.count >= 2 {
                if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
                    s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    break
                }
            }
            return s
        }

        value = stripMatchedQuotes(value)

        let prefixes = [
            "authorization:",
            "bearer ",
            "x-api-key:",
            "x-goog-api-key:",
            "api-key:"
        ]

        var changed = true
        while changed && !value.isEmpty {
            changed = false
            let lower = value.lowercased()
            if lower == "bearer" {
                value = ""
                break
            }
            for prefix in prefixes {
                if lower.hasPrefix(prefix) {
                    value = String(value.dropFirst(prefix.count))
                    value = stripMatchedQuotes(value)
                    changed = true
                    break
                }
            }
        }

        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Sanitizes a custom HTTP authentication header name per RFC 9110 token rules,
    /// rejecting empty values, invalid characters, and hop-by-hop/forbidden headers.
    static func sanitizeHeaderName(_ raw: String, fallback: String = "X-API-Key") -> String {
        let strippedZeroWidth = String(raw.unicodeScalars.filter { !zeroWidthScalars.contains($0) })
        var candidate = strippedZeroWidth.trimmingCharacters(in: .whitespacesAndNewlines)
        while candidate.hasSuffix(":") {
            candidate.removeLast()
            candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard !candidate.isEmpty else { return fallback }
        guard candidate.unicodeScalars.allSatisfy({ validHTTPTokenScalars.contains($0) }) else {
            return fallback
        }
        if forbiddenHeaderNames.contains(candidate.lowercased()) {
            return fallback
        }
        return candidate
    }

    static func maskedPreview(for secret: String) -> String {
        let cleaned = sanitizeSecret(secret)
        guard !cleaned.isEmpty else { return "" }
        if cleaned.count > 10 {
            return "\(cleaned.prefix(6))••••\(cleaned.suffix(4))"
        }
        if cleaned.count > 4 {
            return "••••\(cleaned.suffix(4))"
        }
        return "••••"
    }

    static func maskedAPIKeyPreview(for provider: LCAgentProviderKind) -> String? {
        guard let key = loadAPIKey(for: provider), !key.isEmpty else { return nil }
        return maskedPreview(for: key)
    }

    // MARK: - Provider API Keys

    static func saveAPIKey(_ key: String, for provider: LCAgentProviderKind) throws {
        let cleaned = sanitizeSecret(key)
        let account = apiKeyAccount(for: provider)
        if cleaned.isEmpty {
            deleteItem(service: apiKeyService, account: account)
            return
        }
        try saveItem(cleaned, service: apiKeyService, account: account)
    }

    static func loadAPIKey(for provider: LCAgentProviderKind) -> String? {
        guard let raw = loadItem(service: apiKeyService, account: apiKeyAccount(for: provider)) else {
            return nil
        }
        let cleaned = sanitizeSecret(raw)
        return cleaned.isEmpty ? nil : cleaned
    }

    static func deleteAPIKey(for provider: LCAgentProviderKind) {
        deleteItem(service: apiKeyService, account: apiKeyAccount(for: provider))
    }

    static func hasAPIKey(for provider: LCAgentProviderKind) -> Bool {
        if let key = loadAPIKey(for: provider), !key.isEmpty {
            return true
        }
        return false
    }

    // MARK: - OAuth Tokens (Isolated from Provider API Keys)

    static func saveOAuthToken(_ token: String, account: String) throws {
        let cleaned = sanitizeSecret(token)
        let normalizedAccount = oauthAccount(for: account)
        if cleaned.isEmpty {
            deleteItem(service: oauthService, account: normalizedAccount)
            return
        }
        try saveItem(cleaned, service: oauthService, account: normalizedAccount)
    }

    static func loadOAuthToken(account: String) -> String? {
        guard let raw = loadItem(service: oauthService, account: oauthAccount(for: account)) else {
            return nil
        }
        let cleaned = sanitizeSecret(raw)
        return cleaned.isEmpty ? nil : cleaned
    }

    static func deleteOAuthToken(account: String) {
        deleteItem(service: oauthService, account: oauthAccount(for: account))
    }

    static func hasOAuthToken(account: String = "custom") -> Bool {
        if let token = loadOAuthToken(account: account), !token.isEmpty {
            return true
        }
        return false
    }

    static func saveOAuthTokenExpiry(_ date: Date?, account: String = "custom") {
        let expiryAccount = oauthAccount(for: "\(account).expiresAt")
        guard let date else {
            deleteItem(service: oauthService, account: expiryAccount)
            return
        }
        try? saveItem(String(date.timeIntervalSince1970), service: oauthService, account: expiryAccount)
    }

    static func loadOAuthTokenExpiry(account: String = "custom") -> Date? {
        guard let raw = loadItem(service: oauthService, account: oauthAccount(for: "\(account).expiresAt")),
              let timestamp = Double(raw),
              timestamp.isFinite else {
            return nil
        }
        return Date(timeIntervalSince1970: timestamp)
    }

    /// Deletes OAuth access token, refresh token, and expiry ONLY — never touches `apiKeyService`.
    static func deleteOAuthTokens(account: String = "custom") {
        deleteItem(service: oauthService, account: oauthAccount(for: account))
        deleteItem(service: oauthService, account: oauthAccount(for: "\(account).refresh"))
        deleteItem(service: oauthService, account: oauthAccount(for: "\(account).expiresAt"))
    }

    // MARK: - Remote Builder Tokens

    static func saveRemoteBuilderToken(_ token: String, for projectId: String) throws {
        let cleaned = sanitizeSecret(token)
        let account = remoteBuilderAccount(for: projectId)
        if cleaned.isEmpty {
            deleteItem(service: remoteBuilderService, account: account)
            return
        }
        try saveItem(cleaned, service: remoteBuilderService, account: account)
    }

    static func loadRemoteBuilderToken(for projectId: String) -> String? {
        guard let raw = loadItem(service: remoteBuilderService, account: remoteBuilderAccount(for: projectId)) else {
            return nil
        }
        let cleaned = sanitizeSecret(raw)
        return cleaned.isEmpty ? nil : cleaned
    }

    static func deleteRemoteBuilderToken(for projectId: String) {
        deleteItem(service: remoteBuilderService, account: remoteBuilderAccount(for: projectId))
    }

    static func hasRemoteBuilderToken(for projectId: String) -> Bool {
        if let token = loadRemoteBuilderToken(for: projectId), !token.isEmpty {
            return true
        }
        return false
    }

    static func maskedRemoteBuilderTokenPreview(for projectId: String) -> String? {
        guard let token = loadRemoteBuilderToken(for: projectId), !token.isEmpty else { return nil }
        return maskedPreview(for: token)
    }

    // MARK: - AWS SigV4 Credentials

    static func saveAWSCredentials(
        accessKeyID: String,
        secretAccessKey: String,
        sessionToken: String?
    ) throws {
        let cleanedAccessKey = sanitizeSecret(accessKeyID)
        let cleanedSecretKey = sanitizeSecret(secretAccessKey)
        let cleanedSessionToken = sanitizeSecret(sessionToken ?? "")

        if cleanedAccessKey.isEmpty {
            deleteItem(service: awsService, account: awsAccessKeyAccount)
        } else {
            try saveItem(cleanedAccessKey, service: awsService, account: awsAccessKeyAccount)
        }

        if cleanedSecretKey.isEmpty {
            deleteItem(service: awsService, account: awsSecretKeyAccount)
        } else {
            try saveItem(cleanedSecretKey, service: awsService, account: awsSecretKeyAccount)
        }

        if cleanedSessionToken.isEmpty {
            deleteItem(service: awsService, account: awsSessionTokenAccount)
        } else {
            try saveItem(cleanedSessionToken, service: awsService, account: awsSessionTokenAccount)
        }
    }

    static func loadAWSCredentials() -> (accessKeyID: String, secretAccessKey: String, sessionToken: String?)? {
        guard let rawAccessKey = loadItem(service: awsService, account: awsAccessKeyAccount),
              let rawSecretKey = loadItem(service: awsService, account: awsSecretKeyAccount) else {
            return nil
        }

        let accessKeyID = sanitizeSecret(rawAccessKey)
        let secretAccessKey = sanitizeSecret(rawSecretKey)
        guard !accessKeyID.isEmpty, !secretAccessKey.isEmpty else {
            return nil
        }

        let sessionToken: String?
        if let rawSessionToken = loadItem(service: awsService, account: awsSessionTokenAccount) {
            let cleaned = sanitizeSecret(rawSessionToken)
            sessionToken = cleaned.isEmpty ? nil : cleaned
        } else {
            sessionToken = nil
        }

        return (
            accessKeyID: accessKeyID,
            secretAccessKey: secretAccessKey,
            sessionToken: sessionToken
        )
    }

    static func deleteAWSCredentials() {
        deleteItem(service: awsService, account: awsAccessKeyAccount)
        deleteItem(service: awsService, account: awsSecretKeyAccount)
        deleteItem(service: awsService, account: awsSessionTokenAccount)
    }

    static func hasAWSCredentials() -> Bool {
        loadAWSCredentials() != nil
    }

    static func maskedAWSAccessKeyPreview() -> String? {
        guard let creds = loadAWSCredentials() else { return nil }
        return maskedPreview(for: creds.accessKeyID)
    }

    // MARK: - GitHub CLI & API Tokens

    @discardableResult
    static func saveGitHubToken(_ rawToken: String, account: String = githubTokenAccount) -> Bool {
        let cleaned = sanitizeSecret(rawToken)
        if cleaned.isEmpty {
            deleteItem(service: githubService, account: account)
            return true
        }
        do {
            try saveItem(cleaned, service: githubService, account: account)
            return true
        } catch {
            return false
        }
    }

    static func loadGitHubToken(account: String = githubTokenAccount) -> String? {
        guard let raw = loadItem(service: githubService, account: account) else { return nil }
        let cleaned = sanitizeSecret(raw)
        return cleaned.isEmpty ? nil : cleaned
    }

    static func deleteGitHubToken(account: String = githubTokenAccount) {
        deleteItem(service: githubService, account: account)
    }

    @discardableResult
    static func saveGitHubRefreshToken(_ rawToken: String) -> Bool {
        saveGitHubToken(rawToken, account: githubRefreshTokenAccount)
    }

    static func loadGitHubRefreshToken() -> String? {
        loadGitHubToken(account: githubRefreshTokenAccount)
    }

    static func deleteGitHubTokens() {
        deleteItem(service: githubService, account: githubTokenAccount)
        deleteItem(service: githubService, account: githubRefreshTokenAccount)
    }

    static func hasGitHubToken() -> Bool {
        loadGitHubToken() != nil
    }

    static func maskedGitHubTokenPreview() -> String? {
        guard let token = loadGitHubToken() else { return nil }
        return maskedPreview(for: token)
    }

    // MARK: - MCP Server Auth Tokens

    static func saveMCPToken(_ token: String, for serverId: String) throws {
        let cleaned = sanitizeSecret(token)
        let account = mcpAccount(for: serverId)
        if cleaned.isEmpty {
            deleteItem(service: mcpService, account: account)
            return
        }
        try saveItem(cleaned, service: mcpService, account: account)
    }

    static func loadMCPToken(for serverId: String) -> String? {
        guard let raw = loadItem(service: mcpService, account: mcpAccount(for: serverId)) else {
            return nil
        }
        let cleaned = sanitizeSecret(raw)
        return cleaned.isEmpty ? nil : cleaned
    }

    static func deleteMCPToken(for serverId: String) {
        deleteItem(service: mcpService, account: mcpAccount(for: serverId))
    }

    static func hasMCPToken(for serverId: String) -> Bool {
        if let token = loadMCPToken(for: serverId), !token.isEmpty {
            return true
        }
        return false
    }

    static func maskedMCPTokenPreview(for serverId: String) -> String? {
        guard let token = loadMCPToken(for: serverId), !token.isEmpty else { return nil }
        return maskedPreview(for: token)
    }

    // MARK: - Web Search API Keys

    static func saveWebSearchAPIKey(_ key: String, for provider: LCWebSearchProviderKind) throws {
        let cleaned = sanitizeSecret(key)
        let account = webSearchAccount(for: provider)
        if cleaned.isEmpty {
            deleteItem(service: webSearchService, account: account)
            return
        }
        try saveItem(cleaned, service: webSearchService, account: account)
    }

    static func loadWebSearchAPIKey(for provider: LCWebSearchProviderKind) -> String? {
        guard let raw = loadItem(service: webSearchService, account: webSearchAccount(for: provider)) else {
            return nil
        }
        let cleaned = sanitizeSecret(raw)
        return cleaned.isEmpty ? nil : cleaned
    }

    static func deleteWebSearchAPIKey(for provider: LCWebSearchProviderKind) {
        deleteItem(service: webSearchService, account: webSearchAccount(for: provider))
    }

    static func hasWebSearchAPIKey(for provider: LCWebSearchProviderKind) -> Bool {
        if let key = loadWebSearchAPIKey(for: provider), !key.isEmpty {
            return true
        }
        return false
    }

    static func maskedWebSearchAPIKeyPreview(for provider: LCWebSearchProviderKind) -> String? {
        guard let key = loadWebSearchAPIKey(for: provider), !key.isEmpty else { return nil }
        return maskedPreview(for: key)
    }

    // MARK: - Secret Scrubbing

    static func scrubSecrets(from text: String) -> String {
        guard !text.isEmpty else { return text }
        var output = text

        // 1. Scrub any live secrets currently stored in Keychain
        var knownSecrets: [String] = []
        for provider in LCAgentProviderKind.allCases {
            if let key = loadAPIKey(for: provider), key.count >= 6 {
                knownSecrets.append(key)
            }
        }
        if let customOAuth = loadOAuthToken(account: "custom"), customOAuth.count >= 6 {
            knownSecrets.append(customOAuth)
        }
        if let customRefresh = loadOAuthToken(account: "custom.refresh"), customRefresh.count >= 6 {
            knownSecrets.append(customRefresh)
        }
        if let rawAWSSecret = loadItem(service: awsService, account: awsSecretKeyAccount) {
            let cleaned = sanitizeSecret(rawAWSSecret)
            if cleaned.count >= 6 {
                knownSecrets.append(cleaned)
            }
        }
        if let rawAWSSessionToken = loadItem(service: awsService, account: awsSessionTokenAccount) {
            let cleaned = sanitizeSecret(rawAWSSessionToken)
            if cleaned.count >= 6 {
                knownSecrets.append(cleaned)
            }
        }
        for remoteSecret in loadAllItems(service: remoteBuilderService) where remoteSecret.count >= 6 {
            knownSecrets.append(remoteSecret)
        }
        for githubSecret in loadAllItems(service: githubService) where githubSecret.count >= 6 {
            knownSecrets.append(githubSecret)
        }
        for mcpSecret in loadAllItems(service: mcpService) where mcpSecret.count >= 6 {
            knownSecrets.append(mcpSecret)
        }
        for webSearchSecret in loadAllItems(service: webSearchService) where webSearchSecret.count >= 6 {
            knownSecrets.append(webSearchSecret)
        }

        // Replace longest secrets first to avoid partial substring remnants
        for secret in Set(knownSecrets).sorted(by: { $0.count > $1.count }) {
            output = output.replacingOccurrences(of: secret, with: "[REDACTED]")
        }

        // 2. Scrub common API key / bearer / header / query patterns
        for rule in secretRedactionRules {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = rule.regex.stringByReplacingMatches(
                in: output,
                options: [],
                range: range,
                withTemplate: rule.replacement
            )
        }

        return output
    }

    // MARK: Private Helpers

    private struct RedactionRule: @unchecked Sendable {
        let regex: NSRegularExpression
        let replacement: String
    }

    private static let secretRedactionRules: [RedactionRule] = {
        let patterns: [(String, String)] = [
            // Anthropic API keys
            (#"sk-ant-[A-Za-z0-9_\-]{10,}"#, "[REDACTED]"),
            // GitHub personal access, fine-grained, OAuth, and App tokens
            (#"github_pat_[A-Za-z0-9_]{20,}"#, "[REDACTED]"),
            (#"gh[pousr]_[A-Za-z0-9_]{20,}"#, "[REDACTED]"),
            // OpenAI / OpenRouter / DeepSeek keys
            (#"sk-(?:proj-|or-v1-|svcacct-|live-|test-)?[A-Za-z0-9_\-]{16,}"#, "[REDACTED]"),
            // Google AI / Gemini keys
            (#"AIza[0-9A-Za-z_\-]{20,}"#, "[REDACTED]"),
            // AWS Access Key IDs & Bedrock API keys
            (#"AKIA[0-9A-Z]{16}"#, "[REDACTED]"),
            (#"ASIA[0-9A-Z]{16}"#, "[REDACTED]"),
            (#"ABSK[A-Za-z0-9+/=_\-]{12,}"#, "[REDACTED]"),
            (#"bedrock-api-key-[A-Za-z0-9+/=_\-]{12,}"#, "[REDACTED]"),
            // Bearer authorization headers
            (#"(?i)(Bearer\s+)[A-Za-z0-9\-._~+/]+=*"#, "$1[REDACTED]"),
            // Explicit API key / auth headers
            (#"(?i)((?:x-api-key|x-goog-api-key|api-key|x-auth-token|x-amz-security-token)\s*[:=]\s*)([^\s,\"';]+)"#, "$1[REDACTED]"),
            // Sensitive URL query parameters
            (#"([?&](?:key|api_key|apikey|access_token|refresh_token|client_secret|token)=)([^&\s\"']+)"#, "$1[REDACTED]")
        ]
        return patterns.compactMap { pattern, replacement in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
                return nil
            }
            return RedactionRule(regex: regex, replacement: replacement)
        }
    }()

    private static func apiKeyAccount(for provider: LCAgentProviderKind) -> String {
        "apikey.\(provider.rawValue)"
    }

    private static func oauthAccount(for account: String) -> String {
        "oauth.\(account)"
    }

    private static func remoteBuilderAccount(for projectId: String) -> String {
        "remoteBuilder.\(projectId)"
    }

    private static func mcpAccount(for serverId: String) -> String {
        "mcp.\(serverId)"
    }

    private static func webSearchAccount(for provider: LCWebSearchProviderKind) -> String {
        "websearch.\(provider.rawValue)"
    }

    private static func loadAllItems(service: String) -> [String] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitAll
        ]

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return [] }

        if let dataItems = result as? [Data] {
            return dataItems.compactMap { data in
                guard let raw = String(data: data, encoding: .utf8) else { return nil }
                let cleaned = sanitizeSecret(raw)
                return cleaned.isEmpty ? nil : cleaned
            }
        }
        if let singleData = result as? Data, let raw = String(data: singleData, encoding: .utf8) {
            let cleaned = sanitizeSecret(raw)
            return cleaned.isEmpty ? [] : [cleaned]
        }
        return []
    }

    private static func saveItem(_ value: String, service: String, account: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw NSError(
                domain: "LCAgentKeychain",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to encode secret as UTF-8."]
            )
        }

        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]

        let updateAttributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        var status = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData] = data
            addQuery[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }

        guard status == errSecSuccess else {
            let message = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Keychain save failed: \(message)"]
            )
        }
    }

    private static func loadItem(service: String, account: String) -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func deleteItem(service: String, account: String) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - Endpoint Validator

enum LCAgentEndpointValidator {
    private static let zeroWidthScalars: Set<Unicode.Scalar> = [
        "\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}", "\u{FEFF}"
    ]

    private static let permittedLocalSuffixes: [String] = [
        ".local",
        ".lan",
        ".home",
        ".home.arpa",
        ".internal",
        ".ts.net"
    ]

    /// Validates a provider, OAuth, or Remote Builder endpoint URL.
    /// Enforces `https://` for public hosts; permits `http://` only for
    /// `localhost`, `127.0.0.0/8`, RFC1918 private LAN IPs, Tailscale CGNAT `100.64.0.0/10`,
    /// link-local `169.254.0.0/16`, IPv6 `::1` / ULA `fc00::/7` / link-local `fe80::/10`,
    /// and local domain suffixes (`.local`, `.lan`, `.home`, `.home.arpa`, `.internal`, `.ts.net`).
    static func validate(_ urlString: String) throws -> URL {
        let trimmed = stripInvisibleAndTrim(urlString)
        guard !trimmed.isEmpty else {
            throw LCAgentError.invalidEndpointURL("Endpoint URL cannot be empty.")
        }
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw LCAgentError.invalidEndpointURL("Endpoint URL must not contain whitespace.")
        }
        guard trimmed.contains("://") else {
            throw LCAgentError.invalidEndpointURL(
                "URL must start with http:// or https:// (for example, http://127.0.0.1:11434/v1)."
            )
        }
        guard let components = URLComponents(string: trimmed),
              let url = components.url,
              let scheme = components.scheme?.lowercased(),
              !scheme.isEmpty,
              let rawHost = components.host,
              !rawHost.isEmpty else {
            throw LCAgentError.invalidEndpointURL("Malformed URL: \(trimmed)")
        }
        guard components.user == nil && components.password == nil else {
            throw LCAgentError.invalidEndpointURL("Endpoint URL must not contain embedded credentials.")
        }

        if scheme == "https" {
            return url
        }

        if scheme == "http" {
            let normalizedHost = normalizeHost(rawHost)
            if isPermittedLocalHTTP(host: normalizedHost) {
                return url
            }
            throw LCAgentError.invalidEndpointURL(
                "Insecure http:// is only allowed for localhost, LAN (10.x, 172.16-31.x, 192.168.x), Tailscale (100.64.x, *.ts.net), link-local, or *.local/*.lan/*.home/*.internal hosts. Use https:// for '\(normalizedHost)'."
            )
        }

        throw LCAgentError.invalidEndpointURL("Unsupported scheme '\(scheme)'. Use https:// (or http:// for local endpoints).")
    }

    /// Returns `nil` when `rawURL` is empty or valid, or a concise user-facing validation error message.
    static func validationMessage(for rawURL: String) -> String? {
        let cleaned = stripInvisibleAndTrim(rawURL)
        guard !cleaned.isEmpty else { return nil }
        do {
            _ = try validate(cleaned)
            return nil
        } catch let error as LCAgentError {
            if case .invalidEndpointURL(let detail) = error {
                return detail
            }
            return error.localizedDescription
        } catch {
            return error.localizedDescription
        }
    }

    private static func stripInvisibleAndTrim(_ raw: String) -> String {
        String(raw.unicodeScalars.filter { !zeroWidthScalars.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeHost(_ host: String) -> String {
        var normalized = host.lowercased()
        if normalized.hasPrefix("[") && normalized.hasSuffix("]") {
            normalized = String(normalized.dropFirst().dropLast())
        }
        if normalized.hasSuffix(".") {
            normalized = String(normalized.dropLast())
        }
        return normalized
    }

    private static func isPermittedLocalHTTP(host: String) -> Bool {
        if host == "localhost" || host == "::1" || host == "0:0:0:0:0:0:0:1" {
            return true
        }

        for suffix in permittedLocalSuffixes {
            if host.hasSuffix(suffix) {
                let prefix = host.dropLast(suffix.count)
                if !prefix.isEmpty && !prefix.hasPrefix(".") && !prefix.hasSuffix(".") {
                    return true
                }
                return false
            }
        }

        if let ipv4 = parseIPv4(host) {
            return isPermittedLocalIPv4(ipv4)
        }

        if host.contains(":"), isPermittedLocalIPv6(host) {
            return true
        }

        return false
    }

    private static func isPermittedLocalIPv4(_ ipv4: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        // Loopback: 127.0.0.0/8 (includes 127.0.0.1)
        if ipv4.0 == 127 {
            return true
        }
        // RFC 1918: 10.0.0.0/8
        if ipv4.0 == 10 {
            return true
        }
        // RFC 1918: 172.16.0.0/12
        if ipv4.0 == 172 && (16...31).contains(ipv4.1) {
            return true
        }
        // RFC 1918: 192.168.0.0/16
        if ipv4.0 == 192 && ipv4.1 == 168 {
            return true
        }
        // Tailscale / CGNAT RFC 6598: 100.64.0.0/10 (100.64.0.0 - 100.127.255.255)
        if ipv4.0 == 100 && (64...127).contains(ipv4.1) {
            return true
        }
        // Link-local RFC 3927: 169.254.0.0/16
        if ipv4.0 == 169 && ipv4.1 == 254 {
            return true
        }
        return false
    }

    private static func isPermittedLocalIPv6(_ host: String) -> Bool {
        let withoutZone = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        var addr = in6_addr()
        let result = withoutZone.withCString { cStr in
            inet_pton(AF_INET6, cStr, &addr)
        }
        guard result == 1 else { return false }

        let bytes: [UInt8] = withUnsafeBytes(of: &addr) { Array($0) }
        guard bytes.count == 16 else { return false }

        // Loopback ::1
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
            return true
        }
        // ULA fc00::/7 (fc00:: - fdff::)
        if (bytes[0] & 0xFE) == 0xFC {
            return true
        }
        // Link-local fe80::/10 (fe80:: - febf::)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
            return true
        }
        // IPv4-mapped IPv6 ::ffff:a.b.c.d
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            return isPermittedLocalIPv4((bytes[12], bytes[13], bytes[14], bytes[15]))
        }
        return false
    }

    private static func parseIPv4(_ host: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = UInt8(part) else {
                return nil
            }
            octets.append(value)
        }
        return (octets[0], octets[1], octets[2], octets[3])
    }
}

// MARK: - PKCE OAuth 2.0 Authenticator

@MainActor
final class LCAgentOAuthAuthenticator: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var activeSession: ASWebAuthenticationSession?

    private nonisolated static let oauthSession: URLSession = {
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

    override init() {
        super.init()
    }

    func cancel() {
        activeSession?.cancel()
        activeSession = nil
    }

    /// Clears OAuth tokens only (never deletes `.custom` API key).
    func signOut(account: String = "custom") {
        cancel()
        Self.signOut(account: account)
    }

    /// Clears OAuth tokens only (never deletes `.custom` API key).
    nonisolated static func signOut(account: String = "custom") {
        LCAgentKeychain.deleteOAuthTokens(account: account)
    }

    /// Refreshes the stored OAuth access token if it is missing or expires within 60 seconds,
    /// falling back to the stored access token if refresh is unnecessary or unavailable.
    nonisolated static func refreshAccessTokenIfNeeded(
        config: LCAgentOAuthConfig,
        account: String = "custom"
    ) async -> String? {
        let storedAccess = LCAgentKeychain.loadOAuthToken(account: account)
        let expiry = LCAgentKeychain.loadOAuthTokenExpiry(account: account)

        let needsRefresh: Bool
        if storedAccess == nil {
            needsRefresh = true
        } else if let expiry, expiry.timeIntervalSinceNow <= 60 {
            needsRefresh = true
        } else {
            needsRefresh = false
        }

        guard needsRefresh else {
            return storedAccess
        }

        guard let refreshToken = LCAgentKeychain.loadOAuthToken(account: "\(account).refresh"),
              !refreshToken.isEmpty else {
            return storedAccess
        }

        let clientID = config.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty,
              let tokenEndpoint = try? LCAgentEndpointValidator.validate(config.tokenEndpoint) else {
            return storedAccess
        }

        var request = URLRequest(url: tokenEndpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let formPairs: [(String, String)] = [
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", clientID)
        ]
        let formBody = formPairs
            .map { "\(Self.formURLEncode($0.0))=\(Self.formURLEncode($0.1))" }
            .joined(separator: "&")
        request.httpBody = Data(formBody.utf8)

        do {
            let (data, response) = try await oauthSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode),
                  let jsonObject = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let rawAccessToken = jsonObject["access_token"] as? String else {
                return storedAccess
            }

            let sanitizedAccess = LCAgentKeychain.sanitizeSecret(rawAccessToken)
            guard !sanitizedAccess.isEmpty else {
                return storedAccess
            }

            try? LCAgentKeychain.saveOAuthToken(sanitizedAccess, account: account)
            if let rotatedRefresh = jsonObject["refresh_token"] as? String, !rotatedRefresh.isEmpty {
                try? LCAgentKeychain.saveOAuthToken(rotatedRefresh, account: "\(account).refresh")
            }
            if let expiresAt = parseTokenExpiry(from: jsonObject) {
                LCAgentKeychain.saveOAuthTokenExpiry(expiresAt, account: account)
            }
            return sanitizedAccess
        } catch {
            return storedAccess
        }
    }

    /// Runs an RFC 7636 PKCE OAuth 2.0 authorization code flow via `ASWebAuthenticationSession`,
    /// exchanges the authorization code at `config.tokenEndpoint`, and stores the resulting
    /// tokens exclusively in `oauthService` under `account` (isolated from `.custom` API keys).
    @discardableResult
    func authenticate(config: LCAgentOAuthConfig) async throws -> String {
        let authEndpoint = try LCAgentEndpointValidator.validate(config.authorizationEndpoint)
        let tokenEndpoint = try LCAgentEndpointValidator.validate(config.tokenEndpoint)

        let clientID = config.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty else {
            throw LCAgentError.oauthError("OAuth Client ID is required.")
        }

        let redirectURI = config.redirectURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let redirectURL = URL(string: redirectURI),
              let callback = makeCallback(from: redirectURL) else {
            throw LCAgentError.oauthError("Invalid OAuth Redirect URI: \(redirectURI)")
        }

        let pkce = try Self.generatePKCEPair()
        let state = try Self.generateRandomBase64URL(byteCount: 24)

        guard var authComponents = URLComponents(url: authEndpoint, resolvingAgainstBaseURL: false) else {
            throw LCAgentError.oauthError("Could not build authorization URL.")
        }
        var queryItems = authComponents.queryItems ?? []
        queryItems.append(contentsOf: [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ])
        let scope = config.scope.trimmingCharacters(in: .whitespacesAndNewlines)
        if !scope.isEmpty {
            queryItems.append(URLQueryItem(name: "scope", value: scope))
        }
        authComponents.queryItems = queryItems

        guard let authorizationURL = authComponents.url else {
            throw LCAgentError.oauthError("Failed to construct final authorization URL.")
        }

        let callbackURL = try await runWebAuthSession(url: authorizationURL, callback: callback)
        let code = try extractAuthorizationCode(from: callbackURL, expectedState: state)

        let tokenResponse = try await exchangeCodeForToken(
            tokenEndpoint: tokenEndpoint,
            code: code,
            redirectURI: redirectURI,
            clientID: clientID,
            codeVerifier: pkce.verifier
        )

        try LCAgentKeychain.saveOAuthToken(tokenResponse.accessToken, account: "custom")
        if let refreshToken = tokenResponse.refreshToken, !refreshToken.isEmpty {
            try? LCAgentKeychain.saveOAuthToken(refreshToken, account: "custom.refresh")
        }
        LCAgentKeychain.saveOAuthTokenExpiry(tokenResponse.expiresAt, account: "custom")

        return tokenResponse.accessToken
    }

    // MARK: ASWebAuthenticationPresentationContextProviding

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if canImport(UIKit)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let preferredScenes: [UIWindowScene] =
            scenes.filter { $0.activationState == .foregroundActive }
            + scenes.filter { $0.activationState == .foregroundInactive }
            + scenes.filter { $0.activationState != .foregroundActive && $0.activationState != .foregroundInactive }

        for scene in preferredScenes {
            if let keyWindow = scene.windows.first(where: { $0.isKeyWindow }) {
                return keyWindow
            }
            if let window = scene.windows.first {
                return window
            }
            return UIWindow(windowScene: scene)
        }
        preconditionFailure("No connected UIWindowScene available for ASWebAuthenticationSession presentation.")
        #elseif canImport(AppKit)
        if let window = NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first {
            return window
        }
        return NSWindow()
        #endif
    }

    // MARK: PKCE Helpers (RFC 7636)

    nonisolated static func generatePKCEPair() throws -> (verifier: String, challenge: String) {
        let verifier = try generateRandomBase64URL(byteCount: 32)
        let digest = SHA256.hash(data: Data(verifier.utf8))
        let challenge = base64URLEncode(Data(digest))
        return (verifier: verifier, challenge: challenge)
    }

    nonisolated static func generateRandomBase64URL(byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        guard status == errSecSuccess else {
            throw LCAgentError.oauthError("Failed to generate cryptographically secure random bytes (OSStatus \(status)).")
        }
        return base64URLEncode(Data(bytes))
    }

    nonisolated static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: Private Flow Helpers

    private struct TokenExchangeResponse: Sendable {
        let accessToken: String
        let refreshToken: String?
        let expiresAt: Date?
    }

    private func makeCallback(from redirectURL: URL) -> ASWebAuthenticationSession.Callback? {
        guard let scheme = redirectURL.scheme?.lowercased(), !scheme.isEmpty else {
            return nil
        }
        if scheme == "https" {
            guard let host = redirectURL.host, !host.isEmpty else {
                return nil
            }
            return .https(host: host, path: redirectURL.path)
        }
        if scheme == "http" {
            return nil
        }
        return .customScheme(scheme)
    }

    private func runWebAuthSession(
        url: URL,
        callback: ASWebAuthenticationSession.Callback
    ) async throws -> URL {
        #if canImport(UIKit)
        guard UIApplication.shared.connectedScenes.contains(where: { $0 is UIWindowScene }) else {
            throw LCAgentError.oauthError("No active window scene is available to present sign-in.")
        }
        #endif

        cancel()
        defer { activeSession = nil }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                let session = ASWebAuthenticationSession(url: url, callback: callback) { callbackURL, error in
                    if let error {
                        let nsError = error as NSError
                        if nsError.domain == ASWebAuthenticationSessionErrorDomain,
                           nsError.code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                            continuation.resume(throwing: LCAgentError.cancelled)
                        } else {
                            continuation.resume(throwing: LCAgentError.oauthError(error.localizedDescription))
                        }
                        return
                    }
                    guard let callbackURL else {
                        continuation.resume(throwing: LCAgentError.oauthError("Authentication completed without a callback URL."))
                        return
                    }
                    continuation.resume(returning: callbackURL)
                }
                session.presentationContextProvider = self
                session.prefersEphemeralWebBrowserSession = false
                self.activeSession = session

                if !session.start() {
                    self.activeSession = nil
                    continuation.resume(throwing: LCAgentError.oauthError("Could not launch web authentication session."))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    private func extractAuthorizationCode(from callbackURL: URL, expectedState: String) throws -> String {
        guard let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            throw LCAgentError.oauthError("Could not parse OAuth callback URL.")
        }
        let items = components.queryItems ?? []
        let lookup = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, latest in latest })

        if let error = lookup["error"], !error.isEmpty {
            let description = lookup["error_description"] ?? error
            throw LCAgentError.oauthError(description)
        }

        guard let returnedState = lookup["state"], returnedState == expectedState else {
            throw LCAgentError.oauthError("OAuth state mismatch. Authentication response was rejected.")
        }

        guard let code = lookup["code"], !code.isEmpty else {
            throw LCAgentError.oauthError("OAuth callback did not include an authorization code.")
        }

        return code
    }

    private func exchangeCodeForToken(
        tokenEndpoint: URL,
        code: String,
        redirectURI: String,
        clientID: String,
        codeVerifier: String
    ) async throws -> TokenExchangeResponse {
        var request = URLRequest(url: tokenEndpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let formPairs: [(String, String)] = [
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", redirectURI),
            ("client_id", clientID),
            ("code_verifier", codeVerifier)
        ]
        let formBody = formPairs
            .map { "\(Self.formURLEncode($0.0))=\(Self.formURLEncode($0.1))" }
            .joined(separator: "&")
        request.httpBody = Data(formBody.utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.oauthSession.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw LCAgentError.cancelled
        } catch {
            throw LCAgentError.oauthError("Token exchange network error: \(error.localizedDescription)")
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw LCAgentError.oauthError("Token endpoint returned a non-HTTP response.")
        }

        let jsonObject = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

        guard (200...299).contains(httpResponse.statusCode) else {
            let apiMessage = (jsonObject?["error_description"] as? String)
                ?? (jsonObject?["error"] as? String)
                ?? String(data: data, encoding: .utf8)
                ?? "HTTP \(httpResponse.statusCode)"
            let scrubbed = LCAgentKeychain.scrubSecrets(from: apiMessage)
            throw LCAgentError.oauthError("Token exchange failed (HTTP \(httpResponse.statusCode)): \(scrubbed)")
        }

        guard let rawAccessToken = jsonObject?["access_token"] as? String else {
            throw LCAgentError.oauthError("Token endpoint response did not include an access_token.")
        }
        let accessToken = LCAgentKeychain.sanitizeSecret(rawAccessToken)
        guard !accessToken.isEmpty else {
            throw LCAgentError.oauthError("Token endpoint response did not include a valid access_token.")
        }
        let refreshToken = (jsonObject?["refresh_token"] as? String).map { LCAgentKeychain.sanitizeSecret($0) }
        let expiresAt = jsonObject.flatMap { Self.parseTokenExpiry(from: $0) }
        return TokenExchangeResponse(accessToken: accessToken, refreshToken: refreshToken, expiresAt: expiresAt)
    }

    private nonisolated static func parseTokenExpiry(from jsonObject: [String: Any]) -> Date? {
        if let expiresIn = jsonObject["expires_in"] as? Double, expiresIn > 0 {
            return Date().addingTimeInterval(expiresIn)
        }
        if let expiresIn = jsonObject["expires_in"] as? Int, expiresIn > 0 {
            return Date().addingTimeInterval(TimeInterval(expiresIn))
        }
        if let expiresStr = jsonObject["expires_in"] as? String,
           let expiresIn = Double(expiresStr.trimmingCharacters(in: .whitespacesAndNewlines)),
           expiresIn > 0 {
            return Date().addingTimeInterval(expiresIn)
        }
        return nil
    }

    private nonisolated static let formAllowedCharacters: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    private nonisolated static func formURLEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: formAllowedCharacters) ?? value
    }
}
