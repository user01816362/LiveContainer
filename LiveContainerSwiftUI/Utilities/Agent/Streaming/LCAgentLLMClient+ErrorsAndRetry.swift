//
//  LCAgentLLMClient+ErrorsAndRetry.swift
//  LiveContainerSwiftUI
//
//  SSE byte stream and JSON helpers, WAF/HTML error sanitization, and retrying HTTP backend.
//

import Foundation

extension LCAgentLLMClient {
    // MARK: - SSE Byte Stream & JSON Helpers

    static func streamSSEEvents(
        from bytes: URLSession.AsyncBytes,
        onEvent: (String?, String) throws -> Void
    ) async throws {
        var parser = LCSSEParser()
        var chunk = Data()
        chunk.reserveCapacity(4_096)

        for try await byte in bytes {
            try Task.checkCancellation()
            chunk.append(byte)
            if byte == 0x0A || chunk.count >= 4_096 {
                let events = parser.feed(chunk)
                chunk.removeAll(keepingCapacity: true)
                for event in events {
                    try onEvent(event.event, event.data)
                }
            }
        }

        if !chunk.isEmpty {
            for event in parser.feed(chunk) {
                try onEvent(event.event, event.data)
            }
        }
        for event in parser.finish() {
            try onEvent(event.event, event.data)
        }
    }

    static func serializeJSON(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func serializeCompactJSONString(_ object: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        return string
    }

    static func parseJSONObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    static func parseJSONArray(_ text: String) -> [[String: Any]]? {
        guard let data = text.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        return array
    }

    // MARK: - Error Classification & HTML / WAF Sanitization

    static func sanitizeErrorBody(_ rawBody: String) -> (text: String, isHTML: Bool, isWAF: Bool) {
        let trimmed = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", false, false) }

        let lower = trimmed.lowercased()
        let wafSignals = [
            "cloudflare",
            "cf-ray",
            "just a moment",
            "attention required",
            "access denied",
            "enable javascript and cookies",
            "ray id",
            "ddos-guard",
            "incapsula",
            "akamai",
            "sucuri"
        ]
        let isWAF = wafSignals.contains(where: { lower.contains($0) })

        let isHTML = lower.contains("<!doctype")
            || lower.contains("<html")
            || lower.contains("<title")
            || (lower.contains("<body") && lower.contains("</body>"))

        guard isHTML else {
            return (trimmed, false, isWAF)
        }

        // Extract <title> if present.
        var extractedTitle = ""
        if let titleRegex = try? NSRegularExpression(pattern: #"(?is)<title[^>]*>(.*?)</title>"#) {
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = titleRegex.firstMatch(in: trimmed, range: range),
               match.numberOfRanges > 1,
               let titleRange = Range(match.range(at: 1), in: trimmed) {
                extractedTitle = decodeBasicHTMLEntities(String(trimmed[titleRange]))
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // Strip <script> and <style> blocks, then all remaining HTML tags.
        var stripped = trimmed
        for pattern in [#"(?is)<script[^>]*>.*?</script>"#, #"(?is)<style[^>]*>.*?</style>"#, #"(?is)<[^>]+>"#] {
            stripped = stripped.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        stripped = decodeBasicHTMLEntities(stripped)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let cleanText: String
        if !extractedTitle.isEmpty {
            cleanText = extractedTitle
        } else {
            cleanText = stripped
        }

        return (cleanText, true, isWAF)
    }

    private static func decodeBasicHTMLEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }

    private static func responseHeaderValue(_ name: String, in headers: [AnyHashable: Any]?) -> String? {
        guard let headers else { return nil }
        let target = name.lowercased()
        for (key, value) in headers {
            if String(describing: key).lowercased() == target {
                let cleaned = String(describing: value).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    return cleaned
                }
            }
        }
        return nil
    }

    private static func formatOpenRouterMetadataError(
        statusCode: Int,
        rawBody: String,
        fallbackMessage: String
    ) -> String? {
        guard let json = parseJSONObject(rawBody),
              let errDict = json["error"] as? [String: Any] else {
            return nil
        }

        let baseMessage = ((errDict["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 } ?? fallbackMessage
        let metadata = errDict["metadata"] as? [String: Any]

        var notes: [String] = []
        if let reasons = metadata?["reasons"] as? [String], !reasons.isEmpty {
            notes.append("reasons: \(reasons.joined(separator: ", "))")
        }
        if let providerName = (metadata?["provider_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !providerName.isEmpty {
            notes.append("upstream: \(providerName)")
        }
        if let rawDetail = (metadata?["raw"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawDetail.isEmpty {
            let concise = rawDetail.count > 240 ? String(rawDetail.prefix(240)) + "…" : rawDetail
            if !baseMessage.localizedCaseInsensitiveContains(concise) {
                notes.append(concise)
            }
        }

        let suffix = notes.isEmpty ? "" : " (\(notes.joined(separator: "; ")))"
        let lowerBase = baseMessage.lowercased()

        if statusCode == 402 {
            let prefix = (lowerBase.contains("credit") || lowerBase.contains("limit") || lowerBase.contains("afford"))
                ? ""
                : "OpenRouter credits exhausted or spending cap reached: "
            return LCAgentKeychain.scrubSecrets(from: "\(prefix)\(baseMessage)\(suffix)")
        }

        if statusCode == 403 {
            if let reasons = metadata?["reasons"] as? [String], !reasons.isEmpty {
                return LCAgentKeychain.scrubSecrets(
                    from: "OpenRouter moderation blocked request: \(baseMessage)\(suffix)"
                )
            }
            if !notes.isEmpty {
                return LCAgentKeychain.scrubSecrets(from: "\(baseMessage)\(suffix)")
            }
        }

        return nil
    }

    static func classifyProviderError(
        statusCode: Int,
        body rawBody: String,
        provider: LCAgentProviderKind? = nil,
        responseHeaders: [AnyHashable: Any]? = nil
    ) -> LCAgentError {
        let extractedJSON = extractJSONErrorMessage(from: rawBody)
        let sanitized: (text: String, isHTML: Bool, isWAF: Bool)
        if let extractedJSON {
            sanitized = (extractedJSON, false, false)
        } else {
            sanitized = sanitizeErrorBody(rawBody)
        }

        let scrubbed = LCAgentKeychain.scrubSecrets(from: sanitized.text)
        let truncated = scrubbed.count > 1_000 ? String(scrubbed.prefix(1_000)) + "…" : scrubbed
        let lower = truncated.lowercased()

        // OpenRouter HTTP 402 / 403 metadata diagnostics (credits exhausted, spending cap, moderation).
        if provider == .openRouter && (statusCode == 402 || statusCode == 403),
           let openRouterMessage = formatOpenRouterMetadataError(
               statusCode: statusCode,
               rawBody: rawBody,
               fallbackMessage: truncated
           ) {
            return .httpError(statusCode, openRouterMessage)
        }

        if statusCode == 403 {
            let cfRay = responseHeaderValue("cf-ray", in: responseHeaders)
            let serverHeader = responseHeaderValue("server", in: responseHeaders)?.lowercased()
            let isCloudflare = (cfRay != nil) || (serverHeader?.contains("cloudflare") == true)

            if isCloudflare
                && (extractedJSON == nil
                    || sanitized.isWAF
                    || sanitized.isHTML
                    || lower.contains("cloudflare")
                    || lower.contains("cf-aig")
                    || lower.contains("ai gateway")) {
                let rayTag = cfRay.map { " (cf-ray: \($0))" } ?? ""
                return .httpError(
                    403,
                    "Blocked by Cloudflare WAF / AI Gateway\(rayTag). Verify your URL, API key/auth header mode, or cf-aig-authorization header."
                )
            }

            if sanitized.isWAF
                || (sanitized.isHTML && (lower.contains("403") || lower.contains("forbidden") || lower.contains("denied") || lower.contains("moment"))) {
                return .httpError(
                    403,
                    "Blocked by endpoint firewall / WAF (HTTP 403). Verify your URL, API key/auth header mode, or network/VPN."
                )
            }
            let providerHint = provider.map { " for \($0.displayName)" } ?? ""
            if truncated.isEmpty {
                return .httpError(
                    403,
                    "Access forbidden\(providerHint). Check your API key permissions, billing/region, or Authentication Mode."
                )
            }
            if lower.contains("permission") || lower.contains("billing") || lower.contains("auth") {
                return .httpError(403, truncated)
            }
            return .httpError(
                403,
                "\(truncated) Check your API key permissions, billing/region, or Authentication Mode."
            )
        }

        let contextKeywords = [
            "context_length_exceeded",
            "maximum context length",
            "context window",
            "prompt is too long",
            "too many tokens",
            "token count exceeds",
            "exceeds the maximum number of tokens",
            "request too large"
        ]
        if [400, 413, 422, 500].contains(statusCode) && contextKeywords.contains(where: { lower.contains($0) }) {
            return .contextWindowExceeded
        }

        return .httpError(statusCode, truncated)
    }

    private static func extractJSONErrorMessage(from rawBody: String) -> String? {
        guard let json = parseJSONObject(rawBody) else { return nil }
        if let errDict = json["error"] as? [String: Any] {
            if let message = errDict["message"] as? String, !message.isEmpty {
                return message
            }
        } else if let errString = json["error"] as? String, !errString.isEmpty {
            return errString
        }
        if let message = json["message"] as? String, !message.isEmpty {
            return message
        }
        if let detail = json["detail"] as? String, !detail.isEmpty {
            return detail
        }
        return nil
    }

    // MARK: - Smart Retry Policy (WAIT-vs-STOP) & Retrying HTTP Backend

    enum LCRetryPolicy {
        static let maxRetries = 3
        static let maxRetryAfterSeconds: TimeInterval = 60.0
        static let retryableStatusCodes: Set<Int> = [408, 429, 500, 502, 503, 504, 529]
        static let retryableURLErrorCodes: Set<URLError.Code> = [
            .networkConnectionLost,
            .timedOut,
            .notConnectedToInternet
        ]

        enum WaitDecision: Sendable {
            case wait(TimeInterval?)
            case stopImmediately(message: String, retryAfter: TimeInterval)
        }

        /// Evaluates `retry-after-ms` and `retry-after` headers under the 60s WAIT-vs-STOP cap.
        /// Returns `.stopImmediately` if the server asks us to wait longer than 60s.
        static func evaluateWaitDecision(for response: HTTPURLResponse) -> WaitDecision {
            if let requestedSeconds = parseRetryAfterSeconds(from: response) {
                if requestedSeconds > maxRetryAfterSeconds {
                    return .stopImmediately(
                        message: formatLongRetryMessage(seconds: requestedSeconds),
                        retryAfter: requestedSeconds
                    )
                }
                return .wait(max(requestedSeconds, 0.25))
            }
            return .wait(nil)
        }

        /// Parses `retry-after-ms` first, then `retry-after` (float seconds OR RFC 7231 HTTP-date).
        static func parseRetryAfterSeconds(from response: HTTPURLResponse) -> TimeInterval? {
            if let msHeader = response.value(forHTTPHeaderField: "retry-after-ms") {
                let trimmed = msHeader.trimmingCharacters(in: .whitespacesAndNewlines)
                if let ms = Double(trimmed), ms.isFinite, ms >= 0 {
                    return ms / 1_000.0
                }
            }
            if let retryAfterHeader = response.value(forHTTPHeaderField: "Retry-After") {
                return parseRetryAfterValue(retryAfterHeader)
            }
            return nil
        }

        static func parseRetryAfterValue(_ header: String) -> TimeInterval? {
            let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let seconds = Double(trimmed), seconds.isFinite {
                return max(0, seconds)
            }
            let formats = [
                "EEE, dd MMM yyyy HH:mm:ss zzz",   // IMF-fixdate (RFC 7231)
                "EEEE, dd-MMM-yy HH:mm:ss zzz",    // RFC 850
                "EEE MMM d HH:mm:ss yyyy"          // ANSI C asctime
            ]
            for format in formats {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = format
                if let targetDate = formatter.date(from: trimmed) {
                    return max(0, targetDate.timeIntervalSinceNow)
                }
            }
            return nil
        }

        static func formatLongRetryMessage(seconds: TimeInterval) -> String {
            let totalMinutes = max(1, Int(ceil(seconds / 60.0)))
            if totalMinutes >= 120 {
                let hours = Int(round(seconds / 3_600.0))
                return "Rate limited — server requested retry after \(hours) hr."
            }
            return "Rate limited — server requested retry after \(totalMinutes) min."
        }

        static func exponentialBackoff(attempt: Int) -> TimeInterval {
            let base = pow(2.0, Double(max(0, attempt)))
            let jitter = Double.random(in: 0.0...0.5)
            return min(base + jitter, maxRetryAfterSeconds)
        }

        static func reasonDescription(forStatusCode statusCode: Int) -> String {
            switch statusCode {
            case 408:
                return "Request timeout (HTTP 408)"
            case 429:
                return "Rate limited (HTTP 429)"
            case 500:
                return "Provider server error (HTTP 500)"
            case 502:
                return "Bad gateway (HTTP 502)"
            case 503:
                return "Service unavailable (HTTP 503)"
            case 504:
                return "Gateway timeout (HTTP 504)"
            case 529:
                return "Provider overloaded (HTTP 529)"
            default:
                return "Transient error (HTTP \(statusCode))"
            }
        }

        static func reasonDescription(for urlError: URLError) -> String {
            switch urlError.code {
            case .timedOut:
                return "Connection timed out"
            case .networkConnectionLost:
                return "Network connection dropped"
            case .notConnectedToInternet:
                return "Waiting for network"
            default:
                return "Transient network error"
            }
        }

        static func retryableReason(for error: LCAgentError) -> String? {
            guard case .httpError(let statusCode, _) = error else { return nil }
            guard retryableStatusCodes.contains(statusCode) else { return nil }
            return reasonDescription(forStatusCode: statusCode)
        }
    }

    enum RetryingBackend {
        /// Opens a single HTTP streaming attempt. Non-2xx retryable responses are converted into
        /// `RetryableStreamFailure` (respecting the 60s WAIT-vs-STOP cap) so `executeWithStreamRetry`
        /// can coordinate retries and emit `.retryStatus` events cleanly without multiplicative retries.
        static func openStreamOnce(
            for request: URLRequest,
            provider: LCAgentProviderKind? = nil
        ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
            try Task.checkCancellation()
            let (asyncBytes, response) = try await LCAgentLLMClient.apiSession.bytes(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw LCAgentError.networkError("Received non-HTTP response from provider.")
            }

            if (200...299).contains(httpResponse.statusCode) {
                return (asyncBytes, httpResponse)
            }

            let errorBody = await collectErrorBody(from: asyncBytes, maxBytes: 16_384)
            let classified = LCAgentLLMClient.classifyProviderError(
                statusCode: httpResponse.statusCode,
                body: errorBody,
                provider: provider,
                responseHeaders: httpResponse.allHeaderFields
            )

            if LCRetryPolicy.retryableStatusCodes.contains(httpResponse.statusCode) {
                switch LCRetryPolicy.evaluateWaitDecision(for: httpResponse) {
                case .stopImmediately(let message, let retryAfter):
                    throw RetryableStreamFailure.stopImmediately(
                        .httpError(httpResponse.statusCode, message),
                        suggestedDelay: retryAfter
                    )
                case .wait(let suggestedDelay):
                    throw RetryableStreamFailure.transient(
                        underlying: classified,
                        suggestedDelay: suggestedDelay,
                        reason: LCRetryPolicy.reasonDescription(forStatusCode: httpResponse.statusCode)
                    )
                }
            }

            throw classified
        }

        static func data(
            for request: URLRequest,
            provider: LCAgentProviderKind? = nil
        ) async throws -> (Data, HTTPURLResponse) {
            var attempt = 0
            while true {
                try Task.checkCancellation()
                do {
                    let (data, response) = try await LCAgentLLMClient.apiSession.data(for: request)
                    guard let httpResponse = response as? HTTPURLResponse else {
                        throw LCAgentError.networkError("Received non-HTTP response from provider.")
                    }

                    if (200...299).contains(httpResponse.statusCode) {
                        return (data, httpResponse)
                    }

                    let errorBody = String(data: data, encoding: .utf8) ?? ""
                    if LCRetryPolicy.retryableStatusCodes.contains(httpResponse.statusCode) {
                        switch LCRetryPolicy.evaluateWaitDecision(for: httpResponse) {
                        case .stopImmediately(let message, _):
                            throw LCAgentError.httpError(httpResponse.statusCode, message)
                        case .wait(let suggestedDelay):
                            if attempt < LCRetryPolicy.maxRetries {
                                let delay = suggestedDelay ?? LCRetryPolicy.exponentialBackoff(attempt: attempt)
                                attempt += 1
                                try await Task.sleep(for: .seconds(delay))
                                continue
                            }
                        }
                    }

                    throw LCAgentLLMClient.classifyProviderError(
                        statusCode: httpResponse.statusCode,
                        body: errorBody,
                        provider: provider,
                        responseHeaders: httpResponse.allHeaderFields
                    )
                } catch let error as URLError {
                    if error.code == .cancelled {
                        throw LCAgentError.cancelled
                    }
                    if LCRetryPolicy.retryableURLErrorCodes.contains(error.code),
                       attempt < LCRetryPolicy.maxRetries {
                        let delay = LCRetryPolicy.exponentialBackoff(attempt: attempt)
                        attempt += 1
                        try await Task.sleep(for: .seconds(delay))
                        continue
                    }
                    throw LCAgentError.networkError(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
                }
            }
        }

        private static func collectErrorBody(from bytes: URLSession.AsyncBytes, maxBytes: Int) async -> String {
            var collected = Data()
            collected.reserveCapacity(min(maxBytes, 4_096))
            do {
                for try await byte in bytes {
                    collected.append(byte)
                    if collected.count >= maxBytes {
                        break
                    }
                }
            } catch {
                // Best-effort read of error body.
            }
            return String(decoding: collected, as: UTF8.self)
        }
    }
}
