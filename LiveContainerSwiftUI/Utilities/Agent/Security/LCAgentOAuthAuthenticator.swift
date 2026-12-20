//
//  LCAgentOAuthAuthenticator.swift
//  LiveContainerSwiftUI
//
//  RFC 7636 PKCE OAuth 2.0 authenticator backed by ASWebAuthenticationSession.
//

import AuthenticationServices
import CryptoKit
import Foundation
import Security

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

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
