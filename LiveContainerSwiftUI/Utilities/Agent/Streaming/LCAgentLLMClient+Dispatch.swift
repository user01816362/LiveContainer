//
//  LCAgentLLMClient+Dispatch.swift
//  LiveContainerSwiftUI
//
//  Core multi-provider LLM client type, top-level entrypoints, fallback and zero-delta retry dispatch.
//

import Foundation

#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Multi-Provider LLM Client

enum LCAgentLLMClient {
    private static let redirectDelegate = LCAgentRedirectDelegate()
    private static let modelCooldown = LCAgentModelCooldown()

    static let apiSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        configuration.httpAdditionalHeaders = [
            "User-Agent": "LiveContainerStudio/1.0 (iOS; LiveContainer)"
        ]
        return URLSession(configuration: configuration, delegate: redirectDelegate, delegateQueue: nil)
    }()

    static func sniffBase64ImageMIMEType(_ base64: String) -> String {
        let trimmed = base64.drop(while: { $0.isWhitespace || $0.isNewline })
        var payload = trimmed
        let head = trimmed.prefix(64)
        if head.count >= 20, let commaIndex = head.firstIndex(of: ",") {
            let meta = head[..<commaIndex].lowercased()
            if meta.hasPrefix("data:image/") && meta.hasSuffix(";base64") {
                let mime = String(meta.dropFirst(5).dropLast(7))
                switch mime {
                case "image/jpeg", "image/jpg":
                    return "image/jpeg"
                case "image/png":
                    return "image/png"
                case "image/gif":
                    return "image/gif"
                case "image/webp":
                    return "image/webp"
                case "image/bmp", "image/x-ms-bmp":
                    return "image/bmp"
                default:
                    payload = trimmed[trimmed.index(after: commaIndex)...]
                }
            }
        }
        if payload.hasPrefix("/9j/") { return "image/jpeg" }
        if payload.hasPrefix("iVBOR") { return "image/png" }
        if payload.hasPrefix("R0lGOD") { return "image/gif" }
        if payload.hasPrefix("UklGR") { return "image/webp" }
        if payload.hasPrefix("Qk") { return "image/bmp" }
        return "image/png"
    }

    static func streamTurn(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        credentialOverride: LCAgentCredentialOverride? = nil,
        fallbackConfig: LCAgentProviderConfig? = nil,
        fallbackCredentialOverride: LCAgentCredentialOverride? = nil,
        fallbackTools: [LCAgentToolDefinition]? = nil
    ) -> AsyncThrowingStream<LCAgentStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await executeStreamTurnWithFallback(
                        config: config,
                        systemPrompt: systemPrompt,
                        messages: messages,
                        tools: tools,
                        credentialOverride: credentialOverride,
                        fallbackConfig: fallbackConfig,
                        fallbackCredentialOverride: fallbackCredentialOverride,
                        fallbackTools: fallbackTools,
                        continuation: continuation
                    )
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: LCAgentError.cancelled)
                } catch let error as RateLimitedStreamError {
                    continuation.finish(throwing: error.underlying)
                } catch let error as LCAgentError {
                    continuation.finish(throwing: error)
                } catch let error as URLError where error.code == .cancelled {
                    continuation.finish(throwing: LCAgentError.cancelled)
                } catch {
                    continuation.finish(
                        throwing: LCAgentError.networkError(
                            LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
                        )
                    )
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    static func fetchModelCatalog(
        config: LCAgentProviderConfig,
        credentialOverride: LCAgentCredentialOverride? = nil
    ) async throws -> LCAgentModelCatalogResult {
        try Task.checkCancellation()
        let provider = config.activeProvider
        if config.activeWireFormat == .appleOnDevice || provider == .appleFoundationModels {
            return LCAgentModelCatalogResult(
                models: LCAgentProviderKind.appleFoundationModels.fallbackModels,
                isFallback: false,
                fetchError: nil
            )
        }

        do {
            let models = try await fetchModelsStrict(config: config, credentialOverride: credentialOverride)
            if models.isEmpty {
                return LCAgentModelCatalogResult(
                    models: provider.fallbackModels,
                    isFallback: true,
                    fetchError: "Endpoint returned an empty model list; showing built-in defaults."
                )
            }
            return LCAgentModelCatalogResult(
                models: models,
                isFallback: false,
                fetchError: nil
            )
        } catch is CancellationError {
            throw LCAgentError.cancelled
        } catch LCAgentError.cancelled {
            throw LCAgentError.cancelled
        } catch {
            let cleanError = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
            return LCAgentModelCatalogResult(
                models: provider.fallbackModels,
                isFallback: true,
                fetchError: cleanError
            )
        }
    }

    static func fetchAvailableModels(
        config: LCAgentProviderConfig,
        credentialOverride: LCAgentCredentialOverride? = nil
    ) async throws -> [LCAgentModelOption] {
        let result = try await fetchModelCatalog(config: config, credentialOverride: credentialOverride)
        return result.models
    }

    static func testConnection(
        config: LCAgentProviderConfig,
        credentialOverride: LCAgentCredentialOverride? = nil
    ) async throws -> LCAgentConnectionTestResult {
        let startTime = Date()
        func elapsedMs() -> Int {
            max(0, Int(Date().timeIntervalSince(startTime) * 1000))
        }

        let provider = config.activeProvider
        let wireFormat = config.activeWireFormat

        if wireFormat == .appleOnDevice || provider == .appleFoundationModels {
            #if canImport(FoundationModels)
            if #available(iOS 26.0, macOS 26.0, *) {
                let model = SystemLanguageModel.default
                switch model.availability {
                case .available:
                    return LCAgentConnectionTestResult(
                        message: "Apple On-Device Foundation Models ready.",
                        fetchedModels: LCAgentProviderKind.appleFoundationModels.fallbackModels,
                        probeUsedFallback: false,
                        latencyMs: elapsedMs()
                    )
                case .unavailable(let reason):
                    throw LCAgentError.appleOnDeviceUnavailable(appleUnavailableDescription(for: reason))
                }
            }
            #endif
            throw LCAgentError.appleOnDeviceUnavailable("Apple FoundationModels is unavailable on this OS.")
        }

        if wireFormat == .awsBedrockConverse || provider == .awsBedrock {
            let extraHeaders = config.sanitizedExtraHeaders()
            do {
                let models = try await LCAgentBedrockClient.fetchModels(
                    config: config,
                    session: apiSession,
                    credentialOverride: credentialOverride,
                    extraHeaders: extraHeaders
                )
                let message = models.isEmpty
                    ? "Connected to AWS Bedrock (\(config.normalizedAWSRegion))."
                    : "Connected to AWS Bedrock (\(models.count) models available in \(config.normalizedAWSRegion))."
                return LCAgentConnectionTestResult(
                    message: message,
                    fetchedModels: models,
                    probeUsedFallback: false,
                    latencyMs: elapsedMs()
                )
            } catch let error as LCAgentError {
                if case .httpError(let code, _) = error, [403, 404, 405, 501].contains(code) {
                    let probeSummary = try await LCAgentBedrockClient.probeConverse(
                        config: config,
                        session: apiSession,
                        credentialOverride: credentialOverride,
                        extraHeaders: extraHeaders
                    )
                    let trimmedSummary = probeSummary.trimmingCharacters(in: .whitespacesAndNewlines)
                    let message = trimmedSummary.isEmpty
                        ? "Connected to AWS Bedrock via Converse probe (model list returned HTTP \(code))."
                        : trimmedSummary
                    return LCAgentConnectionTestResult(
                        message: message,
                        fetchedModels: [],
                        probeUsedFallback: true,
                        latencyMs: elapsedMs()
                    )
                }
                throw error
            }
        }

        let baseURL = try LCAgentEndpointValidator.validate(config.resolvedBaseURL)
        let credential = try await resolveCredential(config: config, credentialOverride: credentialOverride)

        // Legacy Azure deployment URLs (/openai/deployments/<name>?api-version=...) do not expose /models.
        if provider == .azureOpenAI && isLegacyAzureDeploymentURL(baseURL) {
            try await probeEndpointWithNonStreamingRequest(
                config: config,
                baseURL: baseURL,
                credential: credential,
                credentialOverride: credentialOverride
            )
            return LCAgentConnectionTestResult(
                message: "Connected to Azure OpenAI deployment.",
                fetchedModels: [],
                probeUsedFallback: true,
                latencyMs: elapsedMs()
            )
        }

        // OpenRouter's /models endpoint is public; verify the API key via GET /api/v1/key first.
        if provider == .openRouter {
            let keyURL = resolveOpenRouterKeyURL(baseURL: baseURL)
            var keyRequest = URLRequest(url: keyURL)
            keyRequest.httpMethod = "GET"
            keyRequest.timeoutInterval = 30
            applyRequestHeaders(to: &keyRequest, config: config, credential: credential, isStreaming: false)
            _ = try await RetryingBackend.data(for: keyRequest, provider: .openRouter)

            let fetched = (try? await fetchModelsStrict(config: config, credentialOverride: credentialOverride)) ?? []
            let message = fetched.isEmpty
                ? "Connected to OpenRouter (API key verified)."
                : "Connected to OpenRouter (\(fetched.count) models available)."
            return LCAgentConnectionTestResult(
                message: message,
                fetchedModels: fetched,
                probeUsedFallback: false,
                latencyMs: elapsedMs()
            )
        }

        do {
            let models = try await fetchModelsStrict(config: config, credentialOverride: credentialOverride)
            let message = models.isEmpty
                ? "Connected to \(provider.displayName)."
                : "Connected to \(provider.displayName) (\(models.count) models available)."
            return LCAgentConnectionTestResult(
                message: message,
                fetchedModels: models,
                probeUsedFallback: false,
                latencyMs: elapsedMs()
            )
        } catch let error as LCAgentError {
            // Scoped keys, gateways, or WAF rules may block GET /models (403/404/405/501) while allowing chat POST.
            if case .httpError(let code, _) = error, [403, 404, 405, 501].contains(code) {
                try await probeEndpointWithNonStreamingRequest(
                    config: config,
                    baseURL: baseURL,
                    credential: credential,
                    credentialOverride: credentialOverride
                )
                return LCAgentConnectionTestResult(
                    message: "Connected to \(provider.displayName) via chat probe (/models returned HTTP \(code)).",
                    fetchedModels: [],
                    probeUsedFallback: true,
                    latencyMs: elapsedMs()
                )
            }
            throw error
        }
    }

    // MARK: - Stream Dispatch & Zero-Delta Retry Wrapper

    final class StreamDeltaTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var emittedVisibleDelta = false

        var hasEmittedVisibleDelta: Bool {
            lock.lock()
            defer { lock.unlock() }
            return emittedVisibleDelta
        }

        func markVisibleDelta() {
            lock.lock()
            emittedVisibleDelta = true
            lock.unlock()
        }
    }

    enum RetryableStreamFailure: Error, Sendable {
        case transient(underlying: LCAgentError, suggestedDelay: TimeInterval?, reason: String)
        case stopImmediately(LCAgentError, suggestedDelay: TimeInterval? = nil)
    }

    private struct RateLimitedStreamError: Error, Sendable {
        let underlying: LCAgentError
        let suggestedDelay: TimeInterval?
    }

    private static func isRateLimitedError(_ error: LCAgentError) -> Bool {
        if case .httpError(429, _) = error {
            return true
        }
        return false
    }

    private static func shouldFallback(on error: Error) -> Bool {
        if Task.isCancelled || error is CancellationError {
            return false
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return false
        }
        if let rateLimited = error as? RateLimitedStreamError {
            return rateLimited.underlying.errorKind != .cancelled
        }
        if let agentError = error as? LCAgentError {
            switch agentError {
            case .cancelled, .missingAPIKey, .oauthError, .invalidEndpointURL:
                return false
            case .httpError(let statusCode, _):
                if statusCode == 401 || statusCode == 403 {
                    return false
                }
                return agentError.errorKind != .auth && agentError.errorKind != .cancelled
            case .networkError, .contextWindowExceeded, .appleOnDeviceUnavailable:
                return agentError.errorKind != .auth && agentError.errorKind != .cancelled
            }
        }
        let kind = LCAgentError.classifyErrorKind(from: error)
        return kind != .auth && kind != .cancelled && kind != .invalidURL
    }

    private static func executeStreamTurnWithFallback(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        credentialOverride: LCAgentCredentialOverride?,
        fallbackConfig: LCAgentProviderConfig?,
        fallbackCredentialOverride: LCAgentCredentialOverride?,
        fallbackTools: [LCAgentToolDefinition]? = nil,
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation
    ) async throws {
        try Task.checkCancellation()

        let primaryModelID = config.selectedModelID
        let effectiveFallback: LCAgentProviderConfig? = {
            guard let fallbackConfig else { return nil }
            let trimmedPrimary = primaryModelID.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedFallback = fallbackConfig.selectedModelID.trimmingCharacters(in: .whitespacesAndNewlines)
            if fallbackConfig.activeProvider == config.activeProvider && trimmedFallback == trimmedPrimary {
                return nil
            }
            return fallbackConfig
        }()
        let resolvedFallbackOverride: LCAgentCredentialOverride? = fallbackCredentialOverride
            ?? (effectiveFallback?.activeProvider == config.activeProvider ? credentialOverride : nil)
        let resolvedFallbackTools = fallbackTools ?? tools

        if let fallback = effectiveFallback,
           let remaining = await modelCooldown.remainingCooldown(
               provider: config.activeProvider,
               modelId: primaryModelID
           ) {
            let remainingSeconds = max(1, Int(ceil(remaining)))
            continuation.yield(
                .retryStatus(
                    attempt: 0,
                    delaySeconds: 0,
                    reason: "Primary rate-limited (\(remainingSeconds)s left) — using \(fallback.selectedModelID)"
                )
            )
            try await executeStreamTurn(
                config: fallback,
                systemPrompt: systemPrompt,
                messages: messages,
                tools: resolvedFallbackTools,
                credentialOverride: resolvedFallbackOverride,
                continuation: continuation
            )
            return
        }

        let primaryTracker = StreamDeltaTracker()

        do {
            try await executeStreamTurn(
                config: config,
                systemPrompt: systemPrompt,
                messages: messages,
                tools: tools,
                credentialOverride: credentialOverride,
                continuation: continuation,
                outerTracker: primaryTracker,
                fastFailOnRateLimit: effectiveFallback != nil
            )
        } catch let rateLimited as RateLimitedStreamError {
            await modelCooldown.markRateLimited(
                provider: config.activeProvider,
                modelId: primaryModelID,
                duration: rateLimited.suggestedDelay ?? 60
            )
            guard let fallback = effectiveFallback,
                  !primaryTracker.hasEmittedVisibleDelta,
                  !Task.isCancelled else {
                throw rateLimited.underlying
            }
            continuation.yield(
                .retryStatus(
                    attempt: 0,
                    delaySeconds: 0,
                    reason: "Primary rate-limited — using \(fallback.selectedModelID)"
                )
            )
            try await executeStreamTurn(
                config: fallback,
                systemPrompt: systemPrompt,
                messages: messages,
                tools: resolvedFallbackTools,
                credentialOverride: resolvedFallbackOverride,
                continuation: continuation
            )
        } catch {
            if let agentError = error as? LCAgentError, isRateLimitedError(agentError) {
                await modelCooldown.markRateLimited(
                    provider: config.activeProvider,
                    modelId: primaryModelID,
                    duration: 60
                )
            }
            guard let fallback = effectiveFallback,
                  !primaryTracker.hasEmittedVisibleDelta,
                  shouldFallback(on: error) else {
                throw error
            }
            continuation.yield(
                .retryStatus(
                    attempt: 0,
                    delaySeconds: 0,
                    reason: "Primary failed — using \(fallback.selectedModelID)"
                )
            )
            try await executeStreamTurn(
                config: fallback,
                systemPrompt: systemPrompt,
                messages: messages,
                tools: resolvedFallbackTools,
                credentialOverride: resolvedFallbackOverride,
                continuation: continuation
            )
        }
    }

    static func executeWithStreamRetry(
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation,
        outerTracker: StreamDeltaTracker? = nil,
        fastFailOnRateLimit: Bool = false,
        operation: (StreamDeltaTracker) async throws -> Void
    ) async throws {
        var retryAttempt = 0
        while true {
            try Task.checkCancellation()
            let tracker = outerTracker ?? StreamDeltaTracker()
            do {
                try await operation(tracker)
                return
            } catch is CancellationError {
                throw LCAgentError.cancelled
            } catch LCAgentError.cancelled {
                throw LCAgentError.cancelled
            } catch let failure as RetryableStreamFailure {
                let trackRateLimit = (outerTracker != nil) && !tracker.hasEmittedVisibleDelta
                switch failure {
                case .stopImmediately(let finalError, let suggestedDelay):
                    if trackRateLimit && isRateLimitedError(finalError) {
                        throw RateLimitedStreamError(underlying: finalError, suggestedDelay: suggestedDelay)
                    }
                    throw finalError
                case .transient(let underlying, let suggestedDelay, let reason):
                    if trackRateLimit && isRateLimitedError(underlying) && fastFailOnRateLimit {
                        throw RateLimitedStreamError(underlying: underlying, suggestedDelay: suggestedDelay)
                    }
                    guard !tracker.hasEmittedVisibleDelta, retryAttempt < LCRetryPolicy.maxRetries else {
                        if trackRateLimit && isRateLimitedError(underlying) {
                            throw RateLimitedStreamError(underlying: underlying, suggestedDelay: suggestedDelay)
                        }
                        throw underlying
                    }
                    retryAttempt += 1
                    let delay = suggestedDelay ?? LCRetryPolicy.exponentialBackoff(attempt: retryAttempt - 1)
                    continuation.yield(.retryStatus(attempt: retryAttempt, delaySeconds: delay, reason: reason))
                    try await Task.sleep(for: .seconds(delay))
                    continue
                }
            } catch let error as LCAgentError {
                if !tracker.hasEmittedVisibleDelta {
                    if isRateLimitedError(error) && fastFailOnRateLimit {
                        throw RateLimitedStreamError(underlying: error, suggestedDelay: nil)
                    }
                    if retryAttempt < LCRetryPolicy.maxRetries,
                       let reason = LCRetryPolicy.retryableReason(for: error) {
                        retryAttempt += 1
                        let delay = LCRetryPolicy.exponentialBackoff(attempt: retryAttempt - 1)
                        continuation.yield(.retryStatus(attempt: retryAttempt, delaySeconds: delay, reason: reason))
                        try await Task.sleep(for: .seconds(delay))
                        continue
                    }
                }
                throw error
            } catch let error as URLError {
                if error.code == .cancelled {
                    throw LCAgentError.cancelled
                }
                if !tracker.hasEmittedVisibleDelta,
                   retryAttempt < LCRetryPolicy.maxRetries,
                   LCRetryPolicy.retryableURLErrorCodes.contains(error.code) {
                    retryAttempt += 1
                    let delay = LCRetryPolicy.exponentialBackoff(attempt: retryAttempt - 1)
                    let reason = LCRetryPolicy.reasonDescription(for: error)
                    continuation.yield(.retryStatus(attempt: retryAttempt, delaySeconds: delay, reason: reason))
                    try await Task.sleep(for: .seconds(delay))
                    continue
                }
                throw LCAgentError.networkError(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
            }
        }
    }

    private static func executeStreamTurn(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        credentialOverride: LCAgentCredentialOverride?,
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation,
        outerTracker: StreamDeltaTracker? = nil,
        fastFailOnRateLimit: Bool = false
    ) async throws {
        try Task.checkCancellation()

        // Run pre-flight message normalization before EVERY wire encoder.
        let normalizedMessages = LCMessageNormalizer.normalize(messages, config: config)

        switch config.activeWireFormat {
        case .claudeMessages:
            try await streamClaudeMessages(
                config: config,
                systemPrompt: systemPrompt,
                messages: normalizedMessages,
                tools: tools,
                credentialOverride: credentialOverride,
                continuation: continuation,
                outerTracker: outerTracker,
                fastFailOnRateLimit: fastFailOnRateLimit
            )
        case .openAIChat:
            try await streamOpenAIChat(
                config: config,
                systemPrompt: systemPrompt,
                messages: normalizedMessages,
                tools: tools,
                credentialOverride: credentialOverride,
                continuation: continuation,
                outerTracker: outerTracker,
                fastFailOnRateLimit: fastFailOnRateLimit
            )
        case .openAIResponses:
            try await streamOpenAIResponses(
                config: config,
                systemPrompt: systemPrompt,
                messages: normalizedMessages,
                tools: tools,
                credentialOverride: credentialOverride,
                continuation: continuation,
                outerTracker: outerTracker,
                fastFailOnRateLimit: fastFailOnRateLimit
            )
        case .geminiNative:
            try await streamGeminiNative(
                config: config,
                systemPrompt: systemPrompt,
                messages: normalizedMessages,
                tools: tools,
                credentialOverride: credentialOverride,
                continuation: continuation,
                outerTracker: outerTracker,
                fastFailOnRateLimit: fastFailOnRateLimit
            )
        case .awsBedrockConverse:
            let extraHeaders = config.sanitizedExtraHeaders()
            if let outerTracker {
                let (proxyStream, proxyContinuation) = AsyncThrowingStream<LCAgentStreamEvent, Error>.makeStream()
                let bedrockTask = Task {
                    do {
                        if let credentialOverride {
                            try await LCAgentBedrockClient.streamConverse(
                                config: config,
                                session: apiSession,
                                systemPrompt: systemPrompt,
                                messages: normalizedMessages,
                                tools: tools,
                                credentialOverride: credentialOverride,
                                extraHeaders: extraHeaders,
                                continuation: proxyContinuation
                            )
                        } else {
                            try await LCAgentBedrockClient.streamConverse(
                                config: config,
                                session: apiSession,
                                systemPrompt: systemPrompt,
                                messages: normalizedMessages,
                                tools: tools,
                                extraHeaders: extraHeaders,
                                continuation: proxyContinuation
                            )
                        }
                        proxyContinuation.finish()
                    } catch {
                        proxyContinuation.finish(throwing: error)
                    }
                }
                try await withTaskCancellationHandler {
                    defer { bedrockTask.cancel() }
                    for try await event in proxyStream {
                        switch event {
                        case .textDelta, .thinkingDelta, .toolInputDelta:
                            outerTracker.markVisibleDelta()
                            continuation.yield(event)
                        case .completedTurn(let blocks, _, _):
                            if !blocks.isEmpty {
                                outerTracker.markVisibleDelta()
                            }
                            continuation.yield(event)
                        case .retryStatus(_, let delay, let reason)
                            where fastFailOnRateLimit
                                && !outerTracker.hasEmittedVisibleDelta
                                && reason.contains("429"):
                            try Task.checkCancellation()
                            bedrockTask.cancel()
                            throw RateLimitedStreamError(
                                underlying: .httpError(429, reason),
                                suggestedDelay: delay
                            )
                        case .retryStatus:
                            continuation.yield(event)
                        }
                    }
                } onCancel: {
                    bedrockTask.cancel()
                }
            } else if let credentialOverride {
                try await LCAgentBedrockClient.streamConverse(
                    config: config,
                    session: apiSession,
                    systemPrompt: systemPrompt,
                    messages: normalizedMessages,
                    tools: tools,
                    credentialOverride: credentialOverride,
                    extraHeaders: extraHeaders,
                    continuation: continuation
                )
            } else {
                try await LCAgentBedrockClient.streamConverse(
                    config: config,
                    session: apiSession,
                    systemPrompt: systemPrompt,
                    messages: normalizedMessages,
                    tools: tools,
                    extraHeaders: extraHeaders,
                    continuation: continuation
                )
            }
        case .appleOnDevice:
            try await streamAppleFoundationModels(
                config: config,
                systemPrompt: systemPrompt,
                messages: normalizedMessages,
                tools: tools,
                continuation: continuation,
                outerTracker: outerTracker
            )
        }
    }
}
