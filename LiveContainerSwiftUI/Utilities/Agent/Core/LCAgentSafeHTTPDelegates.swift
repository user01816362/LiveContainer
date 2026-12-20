//
//  LCAgentSafeHTTPDelegates.swift
//  LiveContainerSwiftUI
//
//  Shared redirect-safe URLSessionTaskDelegate and HTTP header sanitization
//  helpers for AI Agent streaming, Bedrock, MCP, and image generation requests.
//

import Foundation

// MARK: - Safe HTTP Helpers

enum LCAgentSafeHTTPHelpers {
    static let defaultUserAgent = "LiveContainerStudio/1.0 (iOS; LiveContainer)"

    static let safeCrossHostHeaders: Set<String> = [
        "accept",
        "accept-encoding",
        "accept-language",
        "anthropic-version",
        "content-length",
        "content-type",
        "http-referer",
        "user-agent",
        "x-title"
    ]

    static let sensitiveAuthHeaderNames: [String] = [
        "Authorization",
        "x-api-key",
        "x-goog-api-key",
        "api-key",
        "cf-aig-authorization",
        "Cookie"
    ]

    /// Returns `true` when both URLs share the exact same scheme, host, and effective port.
    static func isSameOrigin(_ lhs: URL?, _ rhs: URL?) -> Bool {
        guard let lhs, let rhs,
              let lhsScheme = lhs.scheme?.lowercased(),
              let rhsScheme = rhs.scheme?.lowercased(),
              let lhsHost = lhs.host?.lowercased(),
              let rhsHost = rhs.host?.lowercased() else {
            return false
        }
        guard lhsScheme == rhsScheme, lhsHost == rhsHost else {
            return false
        }
        return effectivePort(for: lhs, scheme: lhsScheme) == effectivePort(for: rhs, scheme: rhsScheme)
    }

    /// Strips sensitive authentication headers from `request`. When `preserveSafeCrossHostOnly`
    /// is `true`, all headers outside `safeCrossHostHeaders` are also stripped.
    static func stripSensitiveHeaders(
        from request: inout URLRequest,
        preserveSafeCrossHostOnly: Bool = false
    ) {
        if preserveSafeCrossHostOnly, let currentHeaders = request.allHTTPHeaderFields {
            for name in currentHeaders.keys {
                if !safeCrossHostHeaders.contains(name.lowercased()) {
                    request.setValue(nil, forHTTPHeaderField: name)
                }
            }
        }
        for header in sensitiveAuthHeaderNames {
            request.setValue(nil, forHTTPHeaderField: header)
        }
    }

    private static func effectivePort(for url: URL, scheme: String) -> Int? {
        if let port = url.port {
            return port
        }
        switch scheme {
        case "http": return 80
        case "https": return 443
        default: return nil
        }
    }
}

// MARK: - Redirect-Safe Ephemeral Session Delegate

internal final class LCAgentRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let original = task.originalRequest ?? task.currentRequest
        let originalHost = original?.url?.host?.lowercased()
        let newHost = request.url?.host?.lowercased()
        let originalScheme = original?.url?.scheme?.lowercased()
        let newScheme = request.url?.scheme?.lowercased()

        let sameHost = (originalHost != nil && originalHost == newHost)
        let isHTTPSUpgrade = (originalScheme == "http" && newScheme == "https")
        let isHTTPSDowngrade = (originalScheme == "https" && newScheme == "http")

        var redirected = request

        // Preserve POST method & body on 307/308, and on same-host HTTP->HTTPS 301/302 upgrades.
        if let original,
           original.httpMethod?.uppercased() == "POST",
           (response.statusCode == 307
            || response.statusCode == 308
            || ((response.statusCode == 301 || response.statusCode == 302) && sameHost && isHTTPSUpgrade)) {
            redirected.httpMethod = "POST"
            if redirected.httpBody == nil {
                redirected.httpBody = original.httpBody
            }
            if redirected.value(forHTTPHeaderField: "Content-Type") == nil,
               let contentType = original.value(forHTTPHeaderField: "Content-Type") {
                redirected.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
        }

        if sameHost && !isHTTPSDowngrade {
            // Preserve auth and custom headers across same-host redirects (e.g. scheme/trailing-slash redirects).
            if let originalHeaders = original?.allHTTPHeaderFields {
                for (name, value) in originalHeaders {
                    if redirected.value(forHTTPHeaderField: name) == nil {
                        redirected.setValue(value, forHTTPHeaderField: name)
                    }
                }
            }
        } else {
            // Strip ALL sensitive auth headers (standard and custom) on cross-host redirect or HTTPS downgrade.
            LCAgentSafeHTTPHelpers.stripSensitiveHeaders(from: &redirected, preserveSafeCrossHostOnly: true)
        }

        if redirected.value(forHTTPHeaderField: "User-Agent") == nil {
            redirected.setValue(LCAgentSafeHTTPHelpers.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        }

        completionHandler(redirected)
    }
}
