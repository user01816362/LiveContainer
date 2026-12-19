//
//  LCLinuxGitHubService.swift
//  LiveContainerSwiftUI
//
//  GitHub authentication (Personal Access Token + OAuth Device Flow), REST API client,
//  and Linux guest git/gh credential environment provisioning.
//

import Foundation
import Observation
import SwiptermKit

@MainActor
@Observable
final class LCLinuxGitHubService {
    static let shared = LCLinuxGitHubService()

    static let tokenCreationSafariURL = URL(
        string: "https://github.com/settings/tokens/new?scopes=repo,workflow,read:org&description=LiveContainer+CLI"
    )!

    private static let authMethodDefaultsKey = "LCLinuxGitHub.authMethod"
    private static let profileDefaultsKey = "LCLinuxGitHub.cachedProfile"
    private static let customClientIDDefaultsKey = "LCLinuxGitHub.customOAuthClientID"
    private static let userAgent = "LiveContainer-Linux-CLI"

    private(set) var isAuthenticated: Bool = false
    private(set) var profile: LCGitHubUserProfile?
    private(set) var authMethod: String = "None"
    private(set) var tokenScopes: [String] = []
    private(set) var isCheckingAuth: Bool = false
    private(set) var activeDeviceChallenge: LCGitHubDeviceCodeChallenge?
    private(set) var deviceFlowStatus: String?
    var lastError: String?
    var customOAuthClientID: String {
        didSet {
            UserDefaults.standard.set(customOAuthClientID, forKey: Self.customClientIDDefaultsKey)
        }
    }

    private var deviceFlowCancelled = false

    private init() {
        self.customOAuthClientID = UserDefaults.standard.string(forKey: Self.customClientIDDefaultsKey) ?? ""
        if let savedMethod = UserDefaults.standard.string(forKey: Self.authMethodDefaultsKey),
           !savedMethod.isEmpty {
            self.authMethod = savedMethod
        }
        if let data = UserDefaults.standard.data(forKey: Self.profileDefaultsKey),
           let cached = try? JSONDecoder().decode(LCGitHubUserProfile.self, from: data) {
            self.profile = cached
        }
        self.isAuthenticated = currentToken() != nil
        if !self.isAuthenticated {
            self.authMethod = "None"
        }
    }

    // MARK: - Token Access

    func currentToken() -> String? {
        LCAgentKeychain.loadGitHubToken()
    }

    // MARK: - Auth Status & PAT Sign-In

    func refreshAuthStatus() async {
        guard let token = currentToken(), !token.isEmpty else {
            isAuthenticated = false
            profile = nil
            tokenScopes = []
            authMethod = "None"
            return
        }

        isCheckingAuth = true
        lastError = nil
        defer { isCheckingAuth = false }

        do {
            let (fetchedProfile, scopes) = try await fetchAuthenticatedProfile(using: token)
            profile = fetchedProfile
            tokenScopes = scopes
            isAuthenticated = true
            if authMethod == "None" || authMethod.isEmpty {
                authMethod = "Personal Access Token"
                UserDefaults.standard.set(authMethod, forKey: Self.authMethodDefaultsKey)
            }
            persistProfile(fetchedProfile)
        } catch {
            let message = error.localizedDescription
            lastError = message
            if case LCLinuxError.githubAPIError(let status, _) = error, status == 401 {
                isAuthenticated = false
                profile = nil
                tokenScopes = []
            }
        }
    }

    @discardableResult
    func savePersonalAccessToken(_ token: String) async throws -> LCGitHubUserProfile {
        let cleaned = LCAgentKeychain.sanitizeSecret(token)
        guard !cleaned.isEmpty else {
            throw LCLinuxError.githubAuthFailed("Personal Access Token cannot be empty.")
        }

        isCheckingAuth = true
        lastError = nil
        defer { isCheckingAuth = false }

        do {
            let (fetchedProfile, scopes) = try await fetchAuthenticatedProfile(using: cleaned)
            guard LCAgentKeychain.saveGitHubToken(cleaned) else {
                throw LCLinuxError.githubAuthFailed("Failed to store GitHub token in Keychain.")
            }
            profile = fetchedProfile
            tokenScopes = scopes
            isAuthenticated = true
            authMethod = "Personal Access Token"
            UserDefaults.standard.set(authMethod, forKey: Self.authMethodDefaultsKey)
            persistProfile(fetchedProfile)
            await LCLinuxWorkspaceManager.shared.syncGitHubEnvironmentIfRunning()
            return fetchedProfile
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    // MARK: - OAuth Device Flow (RFC 8628)

    func startDeviceFlow(
        clientID: String,
        scopes: String = "repo workflow read:org"
    ) async throws -> LCGitHubDeviceCodeChallenge {
        let trimmedClientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedClientID.isEmpty else {
            throw LCLinuxError.githubAuthFailed("A GitHub OAuth App Client ID is required for Device Flow.")
        }

        deviceFlowCancelled = false
        lastError = nil
        deviceFlowStatus = "Requesting device verification code…"

        let url = URL(string: "https://github.com/login/device/code")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        let formBody = formEncodedBody([
            ("client_id", trimmedClientID),
            ("scope", scopes)
        ])
        request.httpBody = Data(formBody.utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LCLinuxError.githubAuthFailed("GitHub returned an invalid response.")
        }
        guard (200...299).contains(http.statusCode) else {
            let detail = Self.extractGitHubErrorMessage(from: data) ?? "HTTP \(http.statusCode)"
            lastError = detail
            deviceFlowStatus = nil
            throw LCLinuxError.githubAuthFailed(detail)
        }

        struct DeviceCodeResponse: Decodable {
            let deviceCode: String
            let userCode: String
            let verificationURI: String
            let expiresIn: Int
            let interval: Int?

            enum CodingKeys: String, CodingKey {
                case deviceCode = "device_code"
                case userCode = "user_code"
                case verificationURI = "verification_uri"
                case expiresIn = "expires_in"
                case interval
            }
        }

        let decoded = try JSONDecoder().decode(DeviceCodeResponse.self, from: data)
        let challenge = LCGitHubDeviceCodeChallenge(
            deviceCode: decoded.deviceCode,
            userCode: decoded.userCode,
            verificationURI: decoded.verificationURI,
            expiresIn: decoded.expiresIn,
            interval: max(decoded.interval ?? 5, 5)
        )
        activeDeviceChallenge = challenge
        deviceFlowStatus = "Enter code \(challenge.userCode) at \(challenge.verificationURI)"
        return challenge
    }

    @discardableResult
    func pollDeviceFlowCompletion(
        clientID: String,
        challenge: LCGitHubDeviceCodeChallenge
    ) async throws -> LCGitHubUserProfile {
        let trimmedClientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedClientID.isEmpty else {
            throw LCLinuxError.githubAuthFailed("Client ID cannot be empty.")
        }

        deviceFlowCancelled = false
        activeDeviceChallenge = challenge
        deviceFlowStatus = "Waiting for browser authorization…"

        defer {
            if activeDeviceChallenge?.deviceCode == challenge.deviceCode {
                activeDeviceChallenge = nil
                deviceFlowStatus = nil
            }
        }

        let deadline = Date().addingTimeInterval(TimeInterval(max(challenge.expiresIn, 30)))
        var pollIntervalSeconds = max(challenge.interval, 5)

        struct DeviceTokenResponse: Decodable {
            let accessToken: String?
            let tokenType: String?
            let scope: String?
            let error: String?
            let errorDescription: String?
            let interval: Int?

            enum CodingKeys: String, CodingKey {
                case accessToken = "access_token"
                case tokenType = "token_type"
                case scope
                case error
                case errorDescription = "error_description"
                case interval
            }
        }

        while Date() < deadline {
            if deviceFlowCancelled || Task.isCancelled {
                activeDeviceChallenge = nil
                deviceFlowStatus = nil
                throw LCLinuxError.githubDeviceFlowCancelled
            }

            try await Task.sleep(for: .seconds(pollIntervalSeconds))

            if deviceFlowCancelled || Task.isCancelled {
                activeDeviceChallenge = nil
                deviceFlowStatus = nil
                throw LCLinuxError.githubDeviceFlowCancelled
            }

            let url = URL(string: "https://github.com/login/oauth/access_token")!
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 30
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.httpBody = Data(formEncodedBody([
                ("client_id", trimmedClientID),
                ("device_code", challenge.deviceCode),
                ("grant_type", "urn:ietf:params:oauth:grant-type:device_code")
            ]).utf8)

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                continue
            }

            let decoded = try JSONDecoder().decode(DeviceTokenResponse.self, from: data)
            if let accessToken = decoded.accessToken, !accessToken.isEmpty {
                deviceFlowStatus = "Verifying GitHub profile…"
                let (fetchedProfile, scopes) = try await fetchAuthenticatedProfile(using: accessToken)
                guard LCAgentKeychain.saveGitHubToken(accessToken) else {
                    throw LCLinuxError.githubAuthFailed("Failed to save GitHub OAuth token in Keychain.")
                }
                profile = fetchedProfile
                tokenScopes = scopes
                isAuthenticated = true
                authMethod = "OAuth Device Flow"
                activeDeviceChallenge = nil
                deviceFlowStatus = nil
                lastError = nil
                UserDefaults.standard.set(authMethod, forKey: Self.authMethodDefaultsKey)
                persistProfile(fetchedProfile)
                await LCLinuxWorkspaceManager.shared.syncGitHubEnvironmentIfRunning()
                return fetchedProfile
            }

            switch decoded.error {
            case "authorization_pending":
                deviceFlowStatus = "Waiting for browser authorization…"
                continue
            case "slow_down":
                pollIntervalSeconds = max(decoded.interval ?? (pollIntervalSeconds + 5), pollIntervalSeconds + 5)
                continue
            case "expired_token":
                activeDeviceChallenge = nil
                deviceFlowStatus = nil
                lastError = LCLinuxError.githubDeviceFlowExpired.localizedDescription
                throw LCLinuxError.githubDeviceFlowExpired
            case "access_denied":
                activeDeviceChallenge = nil
                deviceFlowStatus = nil
                lastError = LCLinuxError.githubDeviceFlowDenied.localizedDescription
                throw LCLinuxError.githubDeviceFlowDenied
            default:
                let message = decoded.errorDescription ?? decoded.error ?? "Unknown OAuth device flow error."
                activeDeviceChallenge = nil
                deviceFlowStatus = nil
                lastError = message
                throw LCLinuxError.githubAuthFailed(message)
            }
        }

        activeDeviceChallenge = nil
        deviceFlowStatus = nil
        lastError = LCLinuxError.githubDeviceFlowExpired.localizedDescription
        throw LCLinuxError.githubDeviceFlowExpired
    }

    func cancelDeviceFlow() {
        deviceFlowCancelled = true
        activeDeviceChallenge = nil
        deviceFlowStatus = nil
    }

    func signOut() {
        cancelDeviceFlow()
        LCAgentKeychain.deleteGitHubTokens()
        isAuthenticated = false
        profile = nil
        tokenScopes = []
        authMethod = "None"
        lastError = nil
        UserDefaults.standard.removeObject(forKey: Self.authMethodDefaultsKey)
        UserDefaults.standard.removeObject(forKey: Self.profileDefaultsKey)
        Task {
            await LCLinuxWorkspaceManager.shared.syncGitHubEnvironmentIfRunning()
        }
    }

    // MARK: - Linux Environment & Guest Git/GH Configuration

    func linuxEnvironmentVariables() -> [String: String] {
        var env: [String: String] = [
            "GIT_TERMINAL_PROMPT": "0"
        ]
        if let token = currentToken(), !token.isEmpty {
            env["GH_TOKEN"] = token
            env["GITHUB_TOKEN"] = token
        }
        if let profile {
            let authorName = (profile.name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? profile.login
            let authorEmail = (profile.email?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "\(profile.login)@users.noreply.github.com"
            env["GIT_AUTHOR_NAME"] = authorName
            env["GIT_COMMITTER_NAME"] = authorName
            env["GIT_AUTHOR_EMAIL"] = authorEmail
            env["GIT_COMMITTER_EMAIL"] = authorEmail
        }
        return env
    }

    /// Configures `/usr/local/bin/lc-git-credential-helper`, `/etc/gitconfig`, and
    /// `/etc/profile.d/livecontainer-github.sh` inside a booted Linux runtime so `git`
    /// and `gh` authenticate automatically with `GH_TOKEN` / `x-access-token`.
    func configureGuestGitHubEnvironment(on runtime: LinuxRuntime) async {
        let fs = runtime.fileSystem
        let envVars = linuxEnvironmentVariables()

        let helperScript = """
        #!/bin/sh
        [ "$1" = "get" ] || exit 0
        token="${GH_TOKEN:-$GITHUB_TOKEN}"
        if [ -z "$token" ] && [ -r /etc/profile.d/livecontainer-github.sh ]; then
          . /etc/profile.d/livecontainer-github.sh >/dev/null 2>&1
          token="${GH_TOKEN:-$GITHUB_TOKEN}"
        fi
        [ -n "$token" ] || exit 0
        printf 'protocol=https\\nhost=github.com\\nusername=x-access-token\\npassword=%s\\n' "$token"
        """

        try? await fs.createDirectory("/usr/local/bin", permissions: 0o755, withIntermediateDirectories: true)
        try? await fs.writeFile(
            "/usr/local/bin/lc-git-credential-helper",
            contents: Data(helperScript.utf8),
            permissions: 0o755
        )

        var gitConfigLines: [String] = [
            "[credential \"https://github.com\"]",
            "\thelper = !/usr/local/bin/lc-git-credential-helper",
            "[credential \"https://gist.github.com\"]",
            "\thelper = !/usr/local/bin/lc-git-credential-helper",
            "[safe]",
            "\tdirectory = *"
        ]
        if let name = envVars["GIT_AUTHOR_NAME"], let email = envVars["GIT_AUTHOR_EMAIL"] {
            gitConfigLines.append("[user]")
            gitConfigLines.append("\tname = \(name)")
            gitConfigLines.append("\temail = \(email)")
        }
        let gitConfigBlock = "# BEGIN LIVECONTAINER GITHUB\n" + gitConfigLines.joined(separator: "\n") + "\n# END LIVECONTAINER GITHUB\n"

        let existingGitConfig = (try? await fs.contents(of: "/etc/gitconfig"))
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let updatedGitConfig = Self.replacingMarkedBlock(
            in: existingGitConfig,
            beginMarker: "# BEGIN LIVECONTAINER GITHUB",
            endMarker: "# END LIVECONTAINER GITHUB",
            replacement: gitConfigBlock
        )
        try? await fs.createDirectory("/etc", permissions: 0o755, withIntermediateDirectories: true)
        try? await fs.writeFile("/etc/gitconfig", contents: Data(updatedGitConfig.utf8), permissions: 0o644)

        try? await fs.createDirectory("/etc/profile.d", permissions: 0o755, withIntermediateDirectories: true)
        if let token = envVars["GH_TOKEN"], !token.isEmpty {
            var lines: [String] = [
                "# Auto-managed by LiveContainer GitHub Service",
                "export GIT_TERMINAL_PROMPT=0",
                "export GH_TOKEN=\(Self.shellSingleQuote(token))",
                "export GITHUB_TOKEN=\(Self.shellSingleQuote(token))"
            ]
            if let name = envVars["GIT_AUTHOR_NAME"] {
                let q = Self.shellSingleQuote(name)
                lines.append("export GIT_AUTHOR_NAME=\(q)")
                lines.append("export GIT_COMMITTER_NAME=\(q)")
            }
            if let email = envVars["GIT_AUTHOR_EMAIL"] {
                let q = Self.shellSingleQuote(email)
                lines.append("export GIT_AUTHOR_EMAIL=\(q)")
                lines.append("export GIT_COMMITTER_EMAIL=\(q)")
            }
            let content = lines.joined(separator: "\n") + "\n"
            try? await fs.writeFile(
                "/etc/profile.d/livecontainer-github.sh",
                contents: Data(content.utf8),
                permissions: 0o600
            )
        } else {
            try? await fs.removeFile("/etc/profile.d/livecontainer-github.sh")
        }
    }

    // MARK: - GitHub REST API Client

    func apiRequest(
        method: String = "GET",
        path: String,
        body: [String: Any]? = nil
    ) async throws -> (statusCode: Int, data: Data) {
        let serializedBody: Data?
        if let body {
            guard JSONSerialization.isValidJSONObject(body) else {
                throw LCLinuxError.githubAuthFailed("GitHub API request body is not a valid JSON object.")
            }
            serializedBody = try JSONSerialization.data(withJSONObject: body, options: [])
        } else {
            serializedBody = nil
        }
        return try await apiRequest(method: method, path: path, bodyData: serializedBody)
    }

    func apiRequest(
        method: String = "GET",
        path: String,
        bodyData: Data?
    ) async throws -> (statusCode: Int, data: Data) {
        guard let token = currentToken(), !token.isEmpty else {
            throw LCLinuxError.githubNotAuthenticated
        }
        let url = try Self.resolveAPIURL(path: path)
        var request = URLRequest(url: url)
        request.httpMethod = method.uppercased()
        request.timeoutInterval = 45
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let bodyData {
            request.httpBody = bodyData
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LCLinuxError.githubAuthFailed("GitHub API returned an invalid response.")
        }
        return (http.statusCode, data)
    }

    // MARK: - Private Helpers

    private func fetchAuthenticatedProfile(using token: String) async throws -> (LCGitHubUserProfile, [String]) {
        let url = URL(string: "https://api.github.com/user")!
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LCLinuxError.githubAuthFailed("GitHub returned an invalid HTTP response.")
        }
        guard (200...299).contains(http.statusCode) else {
            let detail = Self.extractGitHubErrorMessage(from: data) ?? "Authentication rejected"
            throw LCLinuxError.githubAPIError(http.statusCode, detail)
        }

        struct UserAPIResponse: Decodable {
            let login: String
            let name: String?
            let email: String?
            let avatarURL: String?
            let htmlURL: String?

            enum CodingKeys: String, CodingKey {
                case login
                case name
                case email
                case avatarURL = "avatar_url"
                case htmlURL = "html_url"
            }
        }

        let decoded = try JSONDecoder().decode(UserAPIResponse.self, from: data)
        let scopesHeader = http.value(forHTTPHeaderField: "X-OAuth-Scopes") ?? ""
        let scopes = scopesHeader
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let userProfile = LCGitHubUserProfile(
            login: decoded.login,
            name: decoded.name,
            email: decoded.email,
            avatarURL: decoded.avatarURL,
            htmlURL: decoded.htmlURL
        )
        return (userProfile, scopes)
    }

    private func persistProfile(_ profile: LCGitHubUserProfile) {
        if let data = try? JSONEncoder().encode(profile) {
            UserDefaults.standard.set(data, forKey: Self.profileDefaultsKey)
        }
    }

    private static func resolveAPIURL(path: String) throws -> URL {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("https://api.github.com/") || trimmed == "https://api.github.com" {
            guard let url = URL(string: trimmed) else {
                throw LCLinuxError.githubAuthFailed("Invalid GitHub API URL: \(trimmed)")
            }
            return url
        }
        let normalized = trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
        guard let url = URL(string: "https://api.github.com\(normalized)") else {
            throw LCLinuxError.githubAuthFailed("Invalid GitHub API path: \(path)")
        }
        return url
    }

    private func formEncodedBody(_ pairs: [(String, String)]) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        return pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }

    private static func extractGitHubErrorMessage(from data: Data) -> String? {
        struct ErrorBody: Decodable {
            let message: String?
            let errorDescription: String?

            enum CodingKeys: String, CodingKey {
                case message
                case errorDescription = "error_description"
            }
        }
        if let parsed = try? JSONDecoder().decode(ErrorBody.self, from: data) {
            return parsed.errorDescription ?? parsed.message
        }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private static func replacingMarkedBlock(
        in source: String,
        beginMarker: String,
        endMarker: String,
        replacement: String
    ) -> String {
        if let startRange = source.range(of: beginMarker),
           let endRange = source.range(of: endMarker, range: startRange.upperBound..<source.endIndex) {
            var upper = endRange.upperBound
            if upper < source.endIndex && source[upper] == "\n" {
                upper = source.index(after: upper)
            }
            var result = source
            result.replaceSubrange(startRange.lowerBound..<upper, with: replacement)
            return result
        }
        if source.isEmpty {
            return replacement
        }
        return source.hasSuffix("\n") ? (source + replacement) : (source + "\n" + replacement)
    }
}
