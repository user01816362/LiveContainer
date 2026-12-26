//
//  LCAgentKeychain.swift
//  LiveContainerSwiftUI
//
//  Secure Keychain storage for provider API keys, OAuth tokens, AWS/GitHub/MCP/WebSearch
//  credentials, header/secret sanitization, and secret scrubbing.
//

import Foundation
import Security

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

    // MARK: - Profile-Scoped Provider API Keys

    static func saveAPIKey(_ key: String, for config: LCAgentProviderConfig) throws {
        let cleaned = sanitizeSecret(key)
        let account = config.keychainAPIKeyAccount
        if cleaned.isEmpty {
            deleteItem(service: apiKeyService, account: account)
            return
        }
        try saveItem(cleaned, service: apiKeyService, account: account)
    }

    static func loadAPIKey(for config: LCAgentProviderConfig) -> String? {
        guard let raw = loadItem(service: apiKeyService, account: config.keychainAPIKeyAccount) else {
            return nil
        }
        let cleaned = sanitizeSecret(raw)
        return cleaned.isEmpty ? nil : cleaned
    }

    static func deleteAPIKey(for config: LCAgentProviderConfig) {
        deleteItem(service: apiKeyService, account: config.keychainAPIKeyAccount)
    }

    static func hasAPIKey(for config: LCAgentProviderConfig) -> Bool {
        loadAPIKey(for: config) != nil
    }

    static func maskedAPIKeyPreview(for config: LCAgentProviderConfig) -> String? {
        guard let key = loadAPIKey(for: config), !key.isEmpty else { return nil }
        return maskedPreview(for: key)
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
