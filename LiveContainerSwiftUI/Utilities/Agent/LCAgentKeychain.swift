//
//  LCAgentKeychain.swift
//  LiveContainerSwiftUI
//
//  Secure Keychain storage for provider API keys & OAuth tokens, secret scrubbing,
//  endpoint TLS/LAN validation, and RFC 7636 PKCE OAuth authenticator.
//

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

    static func saveAPIKey(_ key: String, for provider: LCAgentProviderKind) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = apiKeyAccount(for: provider)
        if trimmed.isEmpty {
            deleteItem(service: apiKeyService, account: account)
            return
        }
        try saveItem(trimmed, service: apiKeyService, account: account)
    }

    static func loadAPIKey(for provider: LCAgentProviderKind) -> String? {
        loadItem(service: apiKeyService, account: apiKeyAccount(for: provider))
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

    static func saveOAuthToken(_ token: String, account: String) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedAccount = oauthAccount(for: account)
        if trimmed.isEmpty {
            deleteItem(service: oauthService, account: normalizedAccount)
            return
        }
        try saveItem(trimmed, service: oauthService, account: normalizedAccount)
    }

    static func loadOAuthToken(account: String) -> String? {
        loadItem(service: oauthService, account: oauthAccount(for: account))
    }

    static func deleteOAuthToken(account: String) {
        deleteItem(service: oauthService, account: oauthAccount(for: account))
    }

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
        // Replace longest secrets first to avoid partial substring remnants
        for secret in knownSecrets.sorted(by: { $0.count > $1.count }) {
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
            // OpenAI / OpenRouter / DeepSeek keys
            (#"sk-(?:proj-|or-v1-|svcacct-|live-|test-)?[A-Za-z0-9_\-]{16,}"#, "[REDACTED]"),
            // Google AI / Gemini keys
            (#"AIza[0-9A-Za-z_\-]{20,}"#, "[REDACTED]"),
            // Bearer authorization headers
            (#"(?i)(Bearer\s+)[A-Za-z0-9\-._~+/]+=*"#, "$1[REDACTED]"),
            // Explicit API key headers
            (#"(?i)((?:x-api-key|x-goog-api-key|api-key)\s*[:=]\s*)([^\s,\"';]+)"#, "$1[REDACTED]"),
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
    /// Validates a provider or OAuth endpoint URL.
    /// Enforces `https://` for remote hosts; permits `http://` only for
    /// `localhost`, `127.0.0.0/8`, `::1`, RFC1918 private LAN IPs, and `*.local`.
    static func validate(_ urlString: String) throws -> URL {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LCAgentError.invalidEndpointURL("Endpoint URL cannot be empty.")
        }
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw LCAgentError.invalidEndpointURL("Endpoint URL must not contain whitespace.")
        }
        guard let components = URLComponents(string: trimmed),
              let url = components.url,
              let scheme = components.scheme?.lowercased(),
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
                "Insecure http:// is only allowed for localhost, 127.0.0.1, ::1, RFC1918 private IPs, or *.local hosts. Use https:// for '\(normalizedHost)'."
            )
        }

        throw LCAgentError.invalidEndpointURL("Unsupported scheme '\(scheme)'. Use https:// (or http:// for local endpoints).")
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

        if host.hasSuffix(".local") {
            let prefix = host.dropLast(".local".count)
            if !prefix.isEmpty && !prefix.hasPrefix(".") && !prefix.hasSuffix(".") {
                return true
            }
            return false
        }

        if let ipv4 = parseIPv4(host) {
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

    override init() {
        super.init()
    }

    func cancel() {
        activeSession?.cancel()
        activeSession = nil
    }

    /// Runs an RFC 7636 PKCE OAuth 2.0 authorization code flow via `ASWebAuthenticationSession`,
    /// exchanges the authorization code at `config.tokenEndpoint`, and stores the resulting
    /// bearer token in `LCAgentKeychain` under `.custom`.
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

        try LCAgentKeychain.saveAPIKey(tokenResponse.accessToken, for: .custom)
        try LCAgentKeychain.saveOAuthToken(tokenResponse.accessToken, account: "custom")
        if let refreshToken = tokenResponse.refreshToken, !refreshToken.isEmpty {
            try? LCAgentKeychain.saveOAuthToken(refreshToken, account: "custom.refresh")
        }

        return tokenResponse.accessToken
    }

    // MARK: ASWebAuthenticationPresentationContextProviding

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if canImport(UIKit)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) {
            if let keyWindow = activeScene.windows.first(where: { $0.isKeyWindow }) {
                return keyWindow
            }
            if let window = activeScene.windows.first {
                return window
            }
            return UIWindow(windowScene: activeScene)
        }
        if let anyWindow = scenes.flatMap(\.windows).first {
            return anyWindow
        }
        if let firstScene = scenes.first {
            return UIWindow(windowScene: firstScene)
        }
        return ASPresentationAnchor()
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
            (data, response) = try await URLSession.shared.data(for: request)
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

        guard let accessToken = jsonObject?["access_token"] as? String, !accessToken.isEmpty else {
            throw LCAgentError.oauthError("Token endpoint response did not include an access_token.")
        }
        let refreshToken = jsonObject?["refresh_token"] as? String
        return TokenExchangeResponse(accessToken: accessToken, refreshToken: refreshToken)
    }

    private static let formAllowedCharacters: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    private static func formURLEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: formAllowedCharacters) ?? value
    }
}
