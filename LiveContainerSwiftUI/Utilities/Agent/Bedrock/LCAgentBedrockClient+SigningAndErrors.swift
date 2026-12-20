//
//  LCAgentBedrockClient+SigningAndErrors.swift
//  LiveContainerSwiftUI
//
//  AWS Bedrock region/auth resolution, SigV4 retry loop, error diagnostics, and JSON helpers.
//

import Foundation

extension LCAgentBedrockClient {
    private static let bedrockService = "bedrock"
    private static let maxRetries = 3
    private static let maxRetryAfterSeconds: TimeInterval = 60.0
    private static let retryableStatusCodes: Set<Int> = [429, 502, 503, 529]
    private static let retryableURLErrorCodes: Set<URLError.Code> = [
        .networkConnectionLost,
        .timedOut,
        .notConnectedToInternet
    ]
    private static let reservedRequestHeaders: Set<String> = [
        "host",
        "content-length",
        "transfer-encoding",
        "connection",
        "authorization",
        "x-amz-date",
        "x-amz-content-sha256",
        "x-amz-security-token"
    ]

    // MARK: - Region, Auth, URL & Request Signing Helpers

    static func resolveValidatedRegion(
        config: LCAgentProviderConfig,
        credentialOverride: LCAgentCredentialOverride?
    ) throws -> String {
        let candidate: String
        if let overrideRegion = credentialOverride?.awsRegion?.trimmingCharacters(in: .whitespacesAndNewlines),
           !overrideRegion.isEmpty {
            candidate = overrideRegion.lowercased()
        } else {
            candidate = config.normalizedAWSRegion.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }

        let isValid = !candidate.isEmpty
            && candidate.count <= 64
            && !candidate.hasPrefix("-")
            && !candidate.hasSuffix("-")
            && !candidate.contains("--")
            && candidate.unicodeScalars.allSatisfy { scalar in
                (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                    || (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                    || scalar.value == 0x2D // -
            }

        guard isValid else {
            throw LCAgentError.invalidEndpointURL(
                "Invalid AWS region '\(candidate)'. Use a region code such as us-east-1 or eu-west-1."
            )
        }
        return candidate
    }

    static func resolveAuth(
        config: LCAgentProviderConfig,
        credentialOverride: LCAgentCredentialOverride?
    ) throws -> ResolvedAuth {
        let mode = credentialOverride?.authMode ?? config.awsAuthMode

        switch mode {
        case .awsSigV4:
            let stored = LCAgentKeychain.loadAWSCredentials()
            let rawAccessKey = credentialOverride?.awsAccessKeyID ?? stored?.accessKeyID ?? ""
            let rawSecretKey = credentialOverride?.awsSecretAccessKey ?? stored?.secretAccessKey ?? ""

            let accessKeyID = LCAgentKeychain.sanitizeSecret(rawAccessKey)
            let secretAccessKey = LCAgentKeychain.sanitizeSecret(rawSecretKey)
            guard !accessKeyID.isEmpty, !secretAccessKey.isEmpty else {
                throw LCAgentError.missingAPIKey(.awsBedrock)
            }

            let sessionToken: String?
            if let overrideSession = credentialOverride?.awsSessionToken {
                let cleaned = LCAgentKeychain.sanitizeSecret(overrideSession)
                sessionToken = cleaned.isEmpty ? nil : cleaned
            } else if let storedSession = stored?.sessionToken {
                let cleaned = LCAgentKeychain.sanitizeSecret(storedSession)
                sessionToken = cleaned.isEmpty ? nil : cleaned
            } else {
                sessionToken = nil
            }

            return .awsSigV4(
                LCAgentAWSCredentials(
                    accessKeyID: accessKeyID,
                    secretAccessKey: secretAccessKey,
                    sessionToken: sessionToken
                )
            )

        case .bearer:
            let secret: String?
            if let overrideSecret = credentialOverride?.secret {
                let cleaned = LCAgentKeychain.sanitizeSecret(overrideSecret)
                secret = cleaned.isEmpty ? nil : cleaned
            } else if let stored = LCAgentKeychain.loadAPIKey(for: .awsBedrock) {
                let cleaned = LCAgentKeychain.sanitizeSecret(stored)
                secret = cleaned.isEmpty ? nil : cleaned
            } else {
                secret = nil
            }
            guard let secret, !secret.isEmpty else {
                throw LCAgentError.missingAPIKey(.awsBedrock)
            }
            return .bearer(secret)

        default:
            // Graceful fallback if an unrelated auth mode was left on config.
            if let stored = LCAgentKeychain.loadAPIKey(for: .awsBedrock), !stored.isEmpty {
                return .bearer(stored)
            }
            if let creds = LCAgentKeychain.loadAWSCredentials() {
                return .awsSigV4(
                    LCAgentAWSCredentials(
                        accessKeyID: creds.accessKeyID,
                        secretAccessKey: creds.secretAccessKey,
                        sessionToken: creds.sessionToken
                    )
                )
            }
            throw LCAgentError.missingAPIKey(.awsBedrock)
        }
    }

    static func buildBedrockURL(
        host: String,
        wirePercentEncodedPath: String,
        queryParameters: [(String, String)]
    ) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.percentEncodedPath = wirePercentEncodedPath

        if !queryParameters.isEmpty {
            let encodedQuery = queryParameters
                .map { name, value in
                    "\(LCAgentAWSSigV4.awsURIEncode(name, encodeSlash: true))=\(LCAgentAWSSigV4.awsURIEncode(value, encodeSlash: true))"
                }
                .joined(separator: "&")
            components.percentEncodedQuery = encodedQuery
        }

        guard let url = components.url else {
            throw LCAgentError.invalidEndpointURL(
                "Could not build AWS Bedrock URL for host '\(host)' and path '\(wirePercentEncodedPath)'."
            )
        }
        return url
    }

    static func buildSignedRequest(
        url: URL,
        method: String,
        wirePercentEncodedPath: String,
        body: Data,
        region: String,
        auth: ResolvedAuth,
        extraHeaders: [String: String],
        acceptHeader: String,
        timeoutInterval: TimeInterval
    ) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeoutInterval
        request.setValue(acceptHeader, forHTTPHeaderField: "Accept")
        if !body.isEmpty || method == "POST" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }

        // Apply sanitized extra headers while protecting AWS auth / framing headers.
        for (rawName, rawValue) in extraHeaders {
            let name = LCAgentKeychain.sanitizeHeaderName(rawName, fallback: "")
            guard !name.isEmpty else { continue }
            let lower = name.lowercased()
            if reservedRequestHeaders.contains(lower) { continue }
            let cleanedValue = String(
                rawValue.unicodeScalars.filter { scalar in
                    scalar != "\r" && scalar != "\n" && !CharacterSet.controlCharacters.contains(scalar)
                }
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedValue.isEmpty else { continue }
            request.setValue(cleanedValue, forHTTPHeaderField: name)
        }

        switch auth {
        case .bearer(let token):
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        case .awsSigV4(let credentials):
            try LCAgentAWSSigV4.sign(
                request: &request,
                wirePercentEncodedPath: wirePercentEncodedPath,
                body: body,
                region: region,
                service: bedrockService,
                credentials: credentials
            )
        }

        return request
    }

    // MARK: - Retrying HTTP Helpers (Fresh SigV4 Re-Signing Per Attempt)

    static func executeRetryingBytes(
        session: URLSession,
        region: String,
        modelID: String,
        authMode: LCAgentAuthMode,
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation,
        makeRequest: () throws -> URLRequest
    ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            let request = try makeRequest()
            do {
                let (asyncBytes, response) = try await session.bytes(for: request)
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw LCAgentError.networkError("Received non-HTTP response from AWS Bedrock.")
                }

                if (200...299).contains(httpResponse.statusCode) {
                    return (asyncBytes, httpResponse)
                }

                let errorBody = await collectErrorBody(from: asyncBytes, maxBytes: 16_384)
                let errorTypeHeader = httpResponse.value(forHTTPHeaderField: "x-amzn-errortype")

                if retryableStatusCodes.contains(httpResponse.statusCode), attempt < maxRetries {
                    let delay = retryDelay(for: httpResponse, attempt: attempt)
                    attempt += 1
                    let reason = httpResponse.statusCode == 429
                        ? "AWS Bedrock throttled request (HTTP 429)"
                        : "AWS Bedrock temporary error (HTTP \(httpResponse.statusCode))"
                    continuation.yield(
                        .retryStatus(attempt: attempt, delaySeconds: delay, reason: reason)
                    )
                    try await Task.sleep(for: .seconds(delay))
                    continue
                }

                throw classifyBedrockError(
                    statusCode: httpResponse.statusCode,
                    errorTypeHeader: errorTypeHeader,
                    rawBody: errorBody,
                    region: region,
                    modelID: modelID,
                    authMode: authMode
                )
            } catch let error as URLError {
                if error.code == .cancelled {
                    throw LCAgentError.cancelled
                }
                if retryableURLErrorCodes.contains(error.code), attempt < maxRetries {
                    let delay = exponentialBackoff(attempt: attempt)
                    attempt += 1
                    continuation.yield(
                        .retryStatus(
                            attempt: attempt,
                            delaySeconds: delay,
                            reason: "Transient network error while contacting AWS Bedrock"
                        )
                    )
                    try await Task.sleep(for: .seconds(delay))
                    continue
                }
                throw LCAgentError.networkError(
                    LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
                )
            }
        }
    }

    static func executeRetryingData(
        session: URLSession,
        region: String,
        modelID: String,
        authMode: LCAgentAuthMode,
        makeRequest: () throws -> URLRequest
    ) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            let request = try makeRequest()
            do {
                let (data, response) = try await session.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw LCAgentError.networkError("Received non-HTTP response from AWS Bedrock.")
                }

                if (200...299).contains(httpResponse.statusCode) {
                    return (data, httpResponse)
                }

                let errorBody = String(data: data, encoding: .utf8) ?? ""
                let errorTypeHeader = httpResponse.value(forHTTPHeaderField: "x-amzn-errortype")

                if retryableStatusCodes.contains(httpResponse.statusCode), attempt < maxRetries {
                    let delay = retryDelay(for: httpResponse, attempt: attempt)
                    attempt += 1
                    try await Task.sleep(for: .seconds(delay))
                    continue
                }

                throw classifyBedrockError(
                    statusCode: httpResponse.statusCode,
                    errorTypeHeader: errorTypeHeader,
                    rawBody: errorBody,
                    region: region,
                    modelID: modelID,
                    authMode: authMode
                )
            } catch let error as URLError {
                if error.code == .cancelled {
                    throw LCAgentError.cancelled
                }
                if retryableURLErrorCodes.contains(error.code), attempt < maxRetries {
                    let delay = exponentialBackoff(attempt: attempt)
                    attempt += 1
                    try await Task.sleep(for: .seconds(delay))
                    continue
                }
                throw LCAgentError.networkError(
                    LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
                )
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
            // Best-effort read of HTTP error payload.
        }
        return String(decoding: collected, as: UTF8.self)
    }

    private static func retryDelay(for response: HTTPURLResponse, attempt: Int) -> TimeInterval {
        if let retryAfterHeader = response.value(forHTTPHeaderField: "Retry-After"),
           let parsed = parseRetryAfter(retryAfterHeader) {
            return min(max(parsed, 0.25), maxRetryAfterSeconds)
        }
        return exponentialBackoff(attempt: attempt)
    }

    private static func exponentialBackoff(attempt: Int) -> TimeInterval {
        let base = pow(2.0, Double(attempt))
        let jitter = Double.random(in: 0.0...0.5)
        return min(base + jitter, maxRetryAfterSeconds)
    }

    private static func parseRetryAfter(_ header: String) -> TimeInterval? {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        if let seconds = Double(trimmed), seconds.isFinite {
            return max(0, seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let targetDate = formatter.date(from: trimmed) {
            return max(0, targetDate.timeIntervalSinceNow)
        }
        return nil
    }

    // MARK: - Rich AWS Bedrock Error Diagnostics

    static func statusCodeForBedrockException(_ exceptionType: String) -> Int {
        let lower = cleanErrorType(exceptionType).lowercased()
        switch lower {
        case "validationexception":
            return 400
        case "accessdeniedexception", "unauthorizedexception":
            return 403
        case "resourcenotfoundexception":
            return 404
        case "modeltimeoutexception":
            return 504
        case "throttlingexception", "servicequotaexceededexception":
            return 429
        case "modelerrorexception":
            return 424
        case "modelstreamerrorexception":
            return 502
        case "serviceunavailableexception", "modelnotreadyexception":
            return 503
        case "internalserverexception":
            return 500
        default:
            return 500
        }
    }

    private static func cleanErrorType(_ raw: String?) -> String {
        guard let raw else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let colonIndex = trimmed.firstIndex(of: ":") {
            return String(trimmed[..<colonIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    private static func recommendedGeoPrefix(for region: String) -> String {
        let lower = region.lowercased()
        if lower.hasPrefix("eu-") { return "eu" }
        if lower.hasPrefix("ap-") { return "apac" }
        if lower.hasPrefix("us-") || lower.hasPrefix("ca-") || lower.hasPrefix("sa-") { return "us" }
        return "global"
    }

    private static func detectGeoPrefixMismatch(modelID: String, region: String) -> String? {
        let lowerModel = modelID.lowercased()
        let lowerRegion = region.lowercased()
        let expected = recommendedGeoPrefix(for: lowerRegion)

        if lowerModel.hasPrefix("us.") && !lowerRegion.hasPrefix("us-") {
            return "Model '\(modelID)' uses the 'us.' geo-prefix, which requires a US AWS region (current region: '\(region)'). Try the '\(expected).' or 'global.' prefix, or switch AWS Region to a US region such as us-east-1."
        }
        if lowerModel.hasPrefix("eu.") && !lowerRegion.hasPrefix("eu-") {
            return "Model '\(modelID)' uses the 'eu.' geo-prefix, which requires an EU AWS region (current region: '\(region)'). Try the '\(expected).' or 'global.' prefix, or switch AWS Region to an EU region such as eu-central-1."
        }
        if (lowerModel.hasPrefix("apac.") || lowerModel.hasPrefix("ap.")) && !lowerRegion.hasPrefix("ap-") {
            return "Model '\(modelID)' uses an Asia-Pacific geo-prefix, which requires an AP AWS region (current region: '\(region)'). Try the '\(expected).' or 'global.' prefix, or switch AWS Region."
        }
        return nil
    }

    static func classifyBedrockError(
        statusCode: Int,
        errorTypeHeader: String?,
        rawBody: String,
        region: String,
        modelID: String,
        authMode: LCAgentAuthMode
    ) -> LCAgentError {
        let errorType = cleanErrorType(errorTypeHeader)
        let extractedMessage = extractBedrockJSONMessage(from: rawBody)
            ?? rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let scrubbed = LCAgentKeychain.scrubSecrets(from: extractedMessage)
        let truncated = scrubbed.count > 1_000 ? String(scrubbed.prefix(1_000)) + "…" : scrubbed

        let combinedLower = "\(errorType) \(truncated)".lowercased()
        let prefix = errorType.isEmpty ? "" : "[\(errorType)] "

        // 1. Context window overflow
        let contextKeywords = [
            "input is too long",
            "prompt is too long",
            "too many tokens",
            "maximum context",
            "context window",
            "exceeds the maximum number of tokens",
            "input length and max_tokens exceed",
            "token count exceeds"
        ]
        if [400, 413, 422].contains(statusCode) && contextKeywords.contains(where: { combinedLower.contains($0) }) {
            return .contextWindowExceeded
        }

        // 2. SigV4 SignatureDoesNotMatch / InvalidSignatureException
        if combinedLower.contains("signaturedoesnotmatch")
            || combinedLower.contains("invalidsignatureexception")
            || (combinedLower.contains("signature") && (combinedLower.contains("does not match") || combinedLower.contains("we calculated") || combinedLower.contains("not yet current") || combinedLower.contains("expired"))) {
            return .httpError(
                statusCode == 403 ? 403 : 401,
                "\(prefix)AWS SigV4 signature verification failed for region '\(region)'. Verify your AWS Secret Access Key, STS Session Token (if using temporary credentials), region, and device clock. Detail: \(truncated)"
            )
        }

        // 3. Expired / Invalid AWS credentials or bearer token
        if combinedLower.contains("expiredtokenexception")
            || combinedLower.contains("unrecognizedclientexception")
            || combinedLower.contains("invalidclienttokenid")
            || combinedLower.contains("security token included in the request is invalid")
            || combinedLower.contains("security token included in the request is expired") {
            let hint = authMode == .awsSigV4
                ? "Verify your AWS Access Key ID, Secret Access Key, and STS Session Token (temporary credentials may have expired)."
                : "Verify your Amazon Bedrock API Key or switch Authentication Mode to AWS SigV4."
            return .httpError(statusCode, "\(prefix)\(truncated) \(hint)")
        }

        // 4. SCP CallWithBearerToken restriction
        if combinedLower.contains("callwithbearertoken")
            || (authMode == .bearer && (statusCode == 401 || (statusCode == 403 && (combinedLower.contains("bearer") || combinedLower.contains("api key") || combinedLower.contains("scp"))))) {
            return .httpError(
                statusCode,
                "\(prefix)AWS Bedrock Bearer API Key request denied. An AWS Organization SCP or IAM policy may block `bedrock:CallWithBearerToken`, or the Bedrock API Key is invalid/expired. Allow `bedrock:CallWithBearerToken` or switch Authentication Mode to AWS SigV4 (IAM). Detail: \(truncated)"
            )
        }

        // 5. AWS Marketplace / Model Access not enabled
        if combinedLower.contains("use case details")
            || combinedLower.contains("aws-marketplace")
            || combinedLower.contains("marketplace")
            || combinedLower.contains("don't have access to the model")
            || combinedLower.contains("model access")
            || combinedLower.contains("enable access")
            || combinedLower.contains("not authorized to perform: aws-marketplace") {
            let modelLabel = modelID.isEmpty ? "this model" : "'\(modelID)'"
            return .httpError(
                statusCode,
                "\(prefix)Model access for \(modelLabel) is not enabled in AWS Bedrock (\(region)). Enable access in AWS Console → Amazon Bedrock → Model access (and ensure Anthropic use-case details / `aws-marketplace:Subscribe` permissions are configured). Detail: \(truncated)"
            )
        }

        // 6. On-demand vs Inference Profile or geo-prefix (us./eu./apac.) mismatch
        if combinedLower.contains("on-demand throughput isn’t supported")
            || combinedLower.contains("on-demand throughput isn't supported")
            || combinedLower.contains("retry your request with the id or arn of an inference profile") {
            let suggestedPrefix = recommendedGeoPrefix(for: region)
            let suggestion = modelID.isEmpty ? "" : " Try '\(suggestedPrefix).\(modelID)' or fetch Inference Profiles."
            return .httpError(
                statusCode,
                "\(prefix)AWS Bedrock requires a cross-region Inference Profile ID for '\(modelID)' in '\(region)'.\(suggestion) Detail: \(truncated)"
            )
        }

        if let geoMismatch = detectGeoPrefixMismatch(modelID: modelID, region: region),
           (statusCode == 400 || statusCode == 403 || statusCode == 404
            || combinedLower.contains("inference profile")
            || combinedLower.contains("not valid")
            || combinedLower.contains("region")
            || combinedLower.contains("identifier")) {
            return .httpError(statusCode, "\(prefix)\(geoMismatch) Detail: \(truncated)")
        }

        // 7. IAM AccessDeniedException
        if statusCode == 403 || combinedLower.contains("accessdeniedexception") || combinedLower.contains("access denied") {
            let base = truncated.isEmpty ? "Access denied by AWS Bedrock (\(region))." : truncated
            return .httpError(
                403,
                "\(prefix)\(base) Ensure IAM allows `bedrock:InvokeModelWithResponseStream`, `bedrock:InvokeModel`, `bedrock:ListInferenceProfiles`, and `bedrock:ListFoundationModels` in '\(region)'."
            )
        }

        // 8. ResourceNotFound / invalid model identifier
        if statusCode == 404 || combinedLower.contains("resourcenotfoundexception") {
            let base = truncated.isEmpty ? "Model '\(modelID)' was not found in AWS Bedrock region '\(region)'." : truncated
            return .httpError(404, "\(prefix)\(base)")
        }

        // 9. Throttling
        if statusCode == 429 || combinedLower.contains("throttlingexception") {
            let base = truncated.isEmpty ? "AWS Bedrock throttled requests in '\(region)'." : truncated
            return .httpError(429, "\(prefix)\(base)")
        }

        // 10. Generic Bedrock error
        let message = truncated.isEmpty
            ? "AWS Bedrock request failed in '\(region)' (HTTP \(statusCode))."
            : "\(prefix)\(truncated)"
        return .httpError(statusCode, message)
    }

    private static func extractBedrockJSONMessage(from rawBody: String) -> String? {
        guard let data = rawBody.data(using: .utf8),
              let json = parseJSONObject(data) else {
            return nil
        }
        if let message = json["message"] as? String, !message.isEmpty {
            return message
        }
        if let message = json["Message"] as? String, !message.isEmpty {
            return message
        }
        if let errDict = json["error"] as? [String: Any],
           let message = errDict["message"] as? String, !message.isEmpty {
            return message
        }
        if let errString = json["error"] as? String, !errString.isEmpty {
            return errString
        }
        return nil
    }

    // MARK: - JSON & Numeric Helpers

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

    static func parseJSONObject(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    static func parseJSONObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return parseJSONObject(data)
    }

    static func intValue(_ raw: Any?) -> Int? {
        if let intVal = raw as? Int { return intVal }
        if let doubleVal = raw as? Double,
           doubleVal.isFinite,
           doubleVal >= -9223372036854775808.0,
           doubleVal < 9223372036854775808.0 {
            return Int(doubleVal)
        }
        if let num = raw as? NSNumber { return num.intValue }
        if let str = raw as? String { return Int(str.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }
}
