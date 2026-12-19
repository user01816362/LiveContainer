//
//  LCAgentImageGenTool.swift
//  LiveContainerSwiftUI
//
//  Multi-provider AI image generation tool (`generate_image`) for the on-device
//  LiveContainer AI Agent. Supports Google Gemini, OpenAI, Azure OpenAI,
//  OpenRouter, xAI, and Custom OpenAI-compatible image endpoints, validates
//  output via UIImage, saves full-resolution PNGs to AgentData/GeneratedImages/,
//  and returns Jetsam-safe chat-sized base64 images inline.
//

import Foundation
import UIKit

// MARK: - Redirect-Safe URLSession Delegates

private final class LCAgentImageGenAPIRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private static let safeCrossHostHeaders: Set<String> = [
        "accept",
        "accept-encoding",
        "accept-language",
        "content-length",
        "content-type",
        "http-referer",
        "user-agent",
        "x-title"
    ]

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
            if let originalHeaders = original?.allHTTPHeaderFields {
                for (name, value) in originalHeaders where redirected.value(forHTTPHeaderField: name) == nil {
                    redirected.setValue(value, forHTTPHeaderField: name)
                }
            }
        } else {
            if let currentHeaders = redirected.allHTTPHeaderFields {
                for name in currentHeaders.keys where !Self.safeCrossHostHeaders.contains(name.lowercased()) {
                    redirected.setValue(nil, forHTTPHeaderField: name)
                }
            }
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
            redirected.setValue(nil, forHTTPHeaderField: "x-api-key")
            redirected.setValue(nil, forHTTPHeaderField: "x-goog-api-key")
            redirected.setValue(nil, forHTTPHeaderField: "api-key")
            redirected.setValue(nil, forHTTPHeaderField: "Cookie")
        }

        completionHandler(redirected)
    }
}

private final class LCAgentImageGenDownloadRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let targetURL = request.url,
              (try? LCAgentWebTools.validateSafeExternalURL(targetURL.absoluteString)) != nil else {
            completionHandler(nil)
            return
        }
        var cleaned = request
        cleaned.setValue(nil, forHTTPHeaderField: "Authorization")
        cleaned.setValue(nil, forHTTPHeaderField: "x-api-key")
        cleaned.setValue(nil, forHTTPHeaderField: "x-goog-api-key")
        cleaned.setValue(nil, forHTTPHeaderField: "api-key")
        cleaned.setValue(nil, forHTTPHeaderField: "Cookie")
        completionHandler(cleaned)
    }
}

// MARK: - Image Generation Tool

enum LCAgentImageGenTool {
    private static let maxRemoteDownloadBytes = 12 * 1024 * 1024
    private static let maxChatImageDimension: CGFloat = 1_600
    /// ~1.1 MB raw image bytes encodes to <= ~1.47 MB base64, staying safely under the 1.5 MB chat budget.
    private static let maxChatImageBinaryBytes = 1_100_000
    private static let requestTimeout: TimeInterval = 120

    private static let apiRedirectDelegate = LCAgentImageGenAPIRedirectDelegate()
    private static let downloadRedirectDelegate = LCAgentImageGenDownloadRedirectDelegate()

    private static let apiSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = requestTimeout
        cfg.timeoutIntervalForResource = 180
        cfg.httpAdditionalHeaders = [
            "User-Agent": "LiveContainerStudio/1.0 (iOS; LiveContainer)"
        ]
        return URLSession(configuration: cfg, delegate: apiRedirectDelegate, delegateQueue: nil)
    }()

    private static let downloadSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 45
        cfg.timeoutIntervalForResource = 90
        cfg.httpAdditionalHeaders = [
            "User-Agent": "LiveContainerStudio/1.0 (iOS; LiveContainer)"
        ]
        return URLSession(configuration: cfg, delegate: downloadRedirectDelegate, delegateQueue: nil)
    }()

    private struct GeneratedImagePayload: Sendable {
        let imageData: Data
        let providerName: String
        let modelID: String
        let revisedPrompt: String?
    }

    // MARK: - Tool Definition

    static let generateImageToolDefinition = LCAgentToolDefinition(
        name: "generate_image",
        description: "Generate an image from a text prompt using the best configured AI image provider (Google Gemini, OpenAI, OpenRouter, xAI, Azure OpenAI, or Custom OpenAI-compatible endpoint). Saves the full-resolution image to AgentData/GeneratedImages/ and returns it inline in chat.",
        inputSchema: [
            "type": .string("object"),
            "properties": .object([
                "prompt": .object([
                    "type": .string("string"),
                    "description": .string("Detailed text prompt describing the image to generate.")
                ]),
                "aspect_ratio": .object([
                    "type": .string("string"),
                    "enum": .array([
                        .string("1:1"),
                        .string("16:9"),
                        .string("9:16"),
                        .string("4:3"),
                        .string("3:4")
                    ]),
                    "description": .string("Desired aspect ratio for the generated image (default '1:1').")
                ]),
                "size": .object([
                    "type": .string("string"),
                    "enum": .array([
                        .string("1024x1024"),
                        .string("1536x1024"),
                        .string("1024x1536")
                    ]),
                    "description": .string("Optional output dimensions for OpenAI-compatible image endpoints (default inferred from aspect_ratio or '1024x1024').")
                ]),
                "model": .object([
                    "type": .string("string"),
                    "description": .string("Optional model ID override (e.g. 'gemini-2.5-flash-image', 'gpt-image-1.5', 'gpt-image-1', 'google/gemini-2.5-flash-image', 'grok-2-image').")
                ]),
                "provider": .object([
                    "type": .string("string"),
                    "enum": .array([
                        .string("auto"),
                        .string("openai"),
                        .string("gemini"),
                        .string("openrouter"),
                        .string("xai"),
                        .string("custom")
                    ]),
                    "description": .string("Provider to use for image generation (default 'auto', which picks the best configured provider with API credentials).")
                ])
            ]),
            "required": .array([.string("prompt")])
        ],
        executionMode: .serialMutating,
        group: .core,
        deferLoading: false
    )

    // MARK: - Execution Entry Points

    static func execute(toolCall: LCAgentToolCall) async -> LCAgentToolExecutionOutcome? {
        guard toolCall.name == "generate_image" else { return nil }
        return await executeGenerateImage(args: toolCall.decodedArguments() ?? [:])
    }

    static func executeGenerateImage(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let prompt = (args["prompt"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            return errorOutcome("Missing required 'prompt' parameter for generate_image.")
        }

        let rawAspectRatio = args["aspect_ratio"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawSize = args["size"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let modelOverride = args["model"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
        let rawProvider = (args["provider"]?.stringValue ?? "auto")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let aspectRatio = normalizeAspectRatio(rawAspectRatio, fallbackSize: rawSize)
        let size = normalizeSize(rawSize, fallbackAspectRatio: aspectRatio)
        let config = loadPersistedProviderConfig()

        let resolvedProvider: LCAgentProviderKind
        do {
            resolvedProvider = try resolveTargetProvider(requested: rawProvider, config: config)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        do {
            let generated: GeneratedImagePayload
            switch resolvedProvider {
            case .gemini:
                generated = try await generateViaGemini(
                    prompt: prompt,
                    aspectRatio: aspectRatio,
                    modelOverride: modelOverride,
                    config: config
                )
            case .openRouter:
                generated = try await generateViaOpenRouter(
                    prompt: prompt,
                    aspectRatio: aspectRatio,
                    modelOverride: modelOverride,
                    config: config
                )
            case .openAI, .azureOpenAI, .xAI, .custom:
                generated = try await generateViaOpenAIImagesEndpoint(
                    provider: resolvedProvider,
                    prompt: prompt,
                    size: size,
                    modelOverride: modelOverride,
                    config: config
                )
            default:
                return errorOutcome(
                    "Provider '\(resolvedProvider.displayName)' does not support image generation."
                )
            }

            return try finalizeAndPersistImage(generated)
        } catch is CancellationError {
            return errorOutcome("Image generation was cancelled.")
        } catch {
            return errorOutcome(error.localizedDescription)
        }
    }

    // MARK: - Provider Selection & Config Loading

    private static func loadPersistedProviderConfig() -> LCAgentProviderConfig {
        let configURL = LCPath.agentDataPath.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: configURL),
              let decoded = try? JSONDecoder().decode(LCAgentProviderConfig.self, from: data) else {
            return LCAgentProviderConfig()
        }
        return decoded
    }

    private static func hasUsableImageCredentials(
        for provider: LCAgentProviderKind,
        config: LCAgentProviderConfig,
        allowUnauthenticatedCustom: Bool
    ) -> Bool {
        switch provider {
        case .gemini, .openAI, .openRouter, .xAI:
            return LCAgentKeychain.hasAPIKey(for: provider)
        case .azureOpenAI:
            let base = config.azureEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
            return !base.isEmpty && LCAgentKeychain.hasAPIKey(for: .azureOpenAI)
        case .custom:
            let base = config.customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !base.isEmpty else { return false }
            if config.customAuthMode == .none {
                return allowUnauthenticatedCustom
            }
            if config.customAuthMode == .oauthPKCE {
                return LCAgentKeychain.hasOAuthToken(account: "custom")
            }
            return LCAgentKeychain.hasAPIKey(for: .custom)
        default:
            return false
        }
    }

    private static func resolveTargetProvider(
        requested: String,
        config: LCAgentProviderConfig
    ) throws -> LCAgentProviderKind {
        switch requested {
        case "", "auto":
            let imageCapable: [LCAgentProviderKind] = [.gemini, .openAI, .openRouter, .xAI, .azureOpenAI, .custom]
            // Prefer the active provider first if it supports image generation and is configured.
            if imageCapable.contains(config.activeProvider),
               hasUsableImageCredentials(
                   for: config.activeProvider,
                   config: config,
                   allowUnauthenticatedCustom: true
               ) {
                return config.activeProvider
            }
            // Otherwise scan configured providers in priority order.
            for candidate in imageCapable {
                if hasUsableImageCredentials(
                    for: candidate,
                    config: config,
                    allowUnauthenticatedCustom: false
                ) {
                    return candidate
                }
            }
            throw LCAgentError.networkError(
                "No image-capable provider credentials found. Configure an API key for Google Gemini, OpenAI, OpenRouter, xAI, Azure OpenAI, or a Custom OpenAI-compatible endpoint in Agent Settings."
            )

        case "gemini", "google":
            guard LCAgentKeychain.hasAPIKey(for: .gemini) else {
                throw LCAgentError.missingAPIKey(.gemini)
            }
            return .gemini

        case "openai":
            guard LCAgentKeychain.hasAPIKey(for: .openAI) else {
                throw LCAgentError.missingAPIKey(.openAI)
            }
            return .openAI

        case "openrouter":
            guard LCAgentKeychain.hasAPIKey(for: .openRouter) else {
                throw LCAgentError.missingAPIKey(.openRouter)
            }
            return .openRouter

        case "xai", "grok":
            guard LCAgentKeychain.hasAPIKey(for: .xAI) else {
                throw LCAgentError.missingAPIKey(.xAI)
            }
            return .xAI

        case "azure", "azureopenai", "azure_openai":
            guard !config.azureEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw LCAgentError.invalidEndpointURL("Azure OpenAI endpoint URL is not configured.")
            }
            guard LCAgentKeychain.hasAPIKey(for: .azureOpenAI) else {
                throw LCAgentError.missingAPIKey(.azureOpenAI)
            }
            return .azureOpenAI

        case "custom", "local":
            guard !config.customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw LCAgentError.invalidEndpointURL("Custom endpoint base URL is not configured.")
            }
            if config.customAuthMode.requiresSecret && !LCAgentKeychain.hasAPIKey(for: .custom) {
                throw LCAgentError.missingAPIKey(.custom)
            }
            return .custom

        default:
            throw LCAgentError.networkError(
                "Unsupported image provider '\(requested)'. Use 'auto', 'gemini', 'openai', 'openrouter', 'xai', or 'custom'."
            )
        }
    }

    // MARK: - 1. Google Gemini Image Generation

    private static func generateViaGemini(
        prompt: String,
        aspectRatio: String,
        modelOverride: String?,
        config: LCAgentProviderConfig
    ) async throws -> GeneratedImagePayload {
        guard let apiKey = LCAgentKeychain.loadAPIKey(for: .gemini).map(LCAgentKeychain.sanitizeSecret),
              !apiKey.isEmpty else {
            throw LCAgentError.missingAPIKey(.gemini)
        }

        let modelID = modelOverride ?? "gemini-2.5-flash-image"
        let baseURL = try LCAgentEndpointValidator.validate(LCAgentProviderKind.gemini.defaultBaseURL)
        let endpoint = try LCAgentLLMClient.resolveGeminiGenerateURL(baseURL: baseURL, modelID: modelID)

        func makeGeminiRequest(includeImageConfig: Bool) throws -> URLRequest {
            var generationConfig: [String: Any] = [
                "responseModalities": ["TEXT", "IMAGE"]
            ]
            if includeImageConfig && !aspectRatio.isEmpty {
                generationConfig["imageConfig"] = [
                    "aspectRatio": aspectRatio
                ]
            }

            let body: [String: Any] = [
                "contents": [
                    [
                        "role": "user",
                        "parts": [
                            ["text": prompt]
                        ]
                    ]
                ],
                "generationConfig": generationConfig
            ]

            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.timeoutInterval = requestTimeout
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            applyExtraHeaders(for: .gemini, config: config, to: &request)
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            return request
        }

        var (data, httpResponse) = try await performDataRequest(try makeGeminiRequest(includeImageConfig: true))
        if httpResponse.statusCode == 400 {
            let errText = String(data: data, encoding: .utf8)?.lowercased() ?? ""
            if errText.contains("imageconfig") || errText.contains("aspectratio") {
                (data, httpResponse) = try await performDataRequest(try makeGeminiRequest(includeImageConfig: false))
            }
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let rawBody = String(data: data, encoding: .utf8) ?? ""
            throw LCAgentLLMClient.classifyProviderError(
                statusCode: httpResponse.statusCode,
                body: rawBody,
                provider: .gemini,
                responseHeaders: httpResponse.allHeaderFields
            )
        }

        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]] else {
            throw LCAgentError.networkError("Gemini returned an unexpected response without image candidates.")
        }

        var extractedImageData: Data? = nil
        var companionTexts: [String] = []

        for candidate in candidates {
            guard let content = candidate["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]] else {
                continue
            }
            for part in parts {
                if let inline = (part["inlineData"] as? [String: Any]) ?? (part["inline_data"] as? [String: Any]),
                   let base64Str = (inline["data"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !base64Str.isEmpty,
                   let decoded = Data(base64Encoded: base64Str, options: [.ignoreUnknownCharacters]) {
                    if extractedImageData == nil {
                        extractedImageData = decoded
                    }
                } else if let text = (part["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !text.isEmpty {
                    companionTexts.append(text)
                }
            }
        }

        guard let imageData = extractedImageData, !imageData.isEmpty else {
            let detail = companionTexts.joined(separator: " ")
            let suffix = detail.isEmpty ? "" : " Model note: \(detail)"
            throw LCAgentError.networkError(
                "Gemini (\(modelID)) did not return an inline image.\(suffix)"
            )
        }

        let note = companionTexts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return GeneratedImagePayload(
            imageData: imageData,
            providerName: LCAgentProviderKind.gemini.displayName,
            modelID: modelID,
            revisedPrompt: note.isEmpty ? nil : note
        )
    }

    // MARK: - 2. OpenAI / Azure / xAI / Custom `/images/generations`

    private static func generateViaOpenAIImagesEndpoint(
        provider: LCAgentProviderKind,
        prompt: String,
        size: String,
        modelOverride: String?,
        config: LCAgentProviderConfig
    ) async throws -> GeneratedImagePayload {
        let baseURLString: String
        switch provider {
        case .openAI:
            baseURLString = LCAgentProviderKind.openAI.defaultBaseURL
        case .xAI:
            baseURLString = LCAgentProviderKind.xAI.defaultBaseURL
        case .azureOpenAI:
            baseURLString = config.azureEndpointURL
        case .custom:
            baseURLString = config.customBaseURL
        default:
            baseURLString = provider.defaultBaseURL
        }

        let baseURL = try LCAgentEndpointValidator.validate(baseURLString)
        let normalizedBase = LCAgentLLMClient.resolveOpenAIBaseURL(baseURL: baseURL, provider: provider)
        guard var components = URLComponents(url: normalizedBase, resolvingAgainstBaseURL: false) else {
            throw LCAgentError.invalidEndpointURL("Could not resolve image generation endpoint URL.")
        }
        if !components.path.lowercased().hasSuffix("/images/generations") {
            components.path += "/images/generations"
        }
        guard let endpoint = components.url else {
            throw LCAgentError.invalidEndpointURL("Could not build /images/generations endpoint URL.")
        }

        let candidateModels: [String]
        if let modelOverride {
            candidateModels = [modelOverride]
        } else {
            switch provider {
            case .openAI:
                candidateModels = ["gpt-image-1.5", "gpt-image-1"]
            case .xAI:
                candidateModels = ["grok-2-image"]
            case .azureOpenAI, .custom:
                candidateModels = ["gpt-image-1"]
            default:
                candidateModels = ["gpt-image-1"]
            }
        }

        var lastError: Error? = nil
        for (index, modelID) in candidateModels.enumerated() {
            let lowerModel = modelID.lowercased()
            var body: [String: Any] = [
                "model": modelID,
                "prompt": prompt,
                "n": 1
            ]

            let isGPTImage = lowerModel.contains("gpt-image")
            let isGrokImage = lowerModel.contains("grok-2-image") || provider == .xAI

            if !isGrokImage {
                body["size"] = size
            }
            if !isGPTImage {
                body["response_format"] = "b64_json"
            }

            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.timeoutInterval = requestTimeout
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            try applyOpenAIStyleAuthHeaders(for: provider, config: config, to: &request)
            applyExtraHeaders(for: provider, config: config, to: &request)
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

            let (data, httpResponse) = try await performDataRequest(request)
            if (200...299).contains(httpResponse.statusCode) {
                return try await parseOpenAIImagesResponse(
                    data: data,
                    providerName: provider.displayName,
                    modelID: modelID
                )
            }

            let rawBody = String(data: data, encoding: .utf8) ?? ""
            let classified = LCAgentLLMClient.classifyProviderError(
                statusCode: httpResponse.statusCode,
                body: rawBody,
                provider: provider,
                responseHeaders: httpResponse.allHeaderFields
            )
            lastError = classified

            // Fallback from gpt-image-1.5 -> gpt-image-1 when model is unavailable on the caller's tier.
            let lowerErr = rawBody.lowercased()
            let isModelUnavailable = httpResponse.statusCode == 404
                || (httpResponse.statusCode == 400 && (
                    lowerErr.contains("model")
                    || lowerErr.contains("does not exist")
                    || lowerErr.contains("not found")
                    || lowerErr.contains("verified")
                ))
            if index + 1 < candidateModels.count && isModelUnavailable {
                continue
            }
            throw classified
        }

        throw lastError ?? LCAgentError.networkError("Image generation failed.")
    }

    private static func parseOpenAIImagesResponse(
        data: Data,
        providerName: String,
        modelID: String
    ) async throws -> GeneratedImagePayload {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let items = root["data"] as? [[String: Any]],
              let first = items.first else {
            throw LCAgentError.networkError("\(providerName) returned an unexpected image response format.")
        }

        let revisedPrompt = (first["revised_prompt"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty

        if let b64Raw = (first["b64_json"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !b64Raw.isEmpty {
            let cleanB64 = stripDataURLPrefix(b64Raw)
            guard let decoded = Data(base64Encoded: cleanB64, options: [.ignoreUnknownCharacters]),
                  !decoded.isEmpty else {
                throw LCAgentError.networkError("\(providerName) returned invalid Base64 image data.")
            }
            return GeneratedImagePayload(
                imageData: decoded,
                providerName: providerName,
                modelID: modelID,
                revisedPrompt: revisedPrompt
            )
        }

        if let urlString = (first["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !urlString.isEmpty {
            if urlString.lowercased().hasPrefix("data:image/") {
                let cleanB64 = stripDataURLPrefix(urlString)
                if let decoded = Data(base64Encoded: cleanB64, options: [.ignoreUnknownCharacters]),
                   !decoded.isEmpty {
                    return GeneratedImagePayload(
                        imageData: decoded,
                        providerName: providerName,
                        modelID: modelID,
                        revisedPrompt: revisedPrompt
                    )
                }
            }
            let downloaded = try await fetchValidatedExternalImage(urlString: urlString)
            return GeneratedImagePayload(
                imageData: downloaded,
                providerName: providerName,
                modelID: modelID,
                revisedPrompt: revisedPrompt
            )
        }

        throw LCAgentError.networkError("\(providerName) image response contained neither b64_json nor url.")
    }

    // MARK: - 3. OpenRouter Image Generation (`POST /api/v1/chat/completions`)

    private static func generateViaOpenRouter(
        prompt: String,
        aspectRatio: String,
        modelOverride: String?,
        config: LCAgentProviderConfig
    ) async throws -> GeneratedImagePayload {
        guard let apiKey = LCAgentKeychain.loadAPIKey(for: .openRouter).map(LCAgentKeychain.sanitizeSecret),
              !apiKey.isEmpty else {
            throw LCAgentError.missingAPIKey(.openRouter)
        }

        let modelID = modelOverride ?? "google/gemini-2.5-flash-image"
        let endpoint = URL(string: "https://openrouter.ai/api/v1/chat/completions")!

        var body: [String: Any] = [
            "model": modelID,
            "modalities": ["image", "text"],
            "messages": [
                [
                    "role": "user",
                    "content": prompt
                ]
            ]
        ]
        if !aspectRatio.isEmpty {
            body["image_config"] = [
                "aspect_ratio": aspectRatio
            ]
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("https://github.com/user01816362/LiveContainer", forHTTPHeaderField: "HTTP-Referer")
        request.setValue("LiveContainer Studio", forHTTPHeaderField: "X-Title")
        applyExtraHeaders(for: .openRouter, config: config, to: &request)
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        let (data, httpResponse) = try await performDataRequest(request)
        guard (200...299).contains(httpResponse.statusCode) else {
            let rawBody = String(data: data, encoding: .utf8) ?? ""
            throw LCAgentLLMClient.classifyProviderError(
                statusCode: httpResponse.statusCode,
                body: rawBody,
                provider: .openRouter,
                responseHeaders: httpResponse.allHeaderFields
            )
        }

        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else {
            throw LCAgentError.networkError("OpenRouter returned an unexpected response without choices.")
        }

        let textContent = (message["content"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty

        if let images = message["images"] as? [Any], !images.isEmpty {
            for item in images {
                if let imageData = try await decodeOpenRouterImageItem(item) {
                    return GeneratedImagePayload(
                        imageData: imageData,
                        providerName: LCAgentProviderKind.openRouter.displayName,
                        modelID: modelID,
                        revisedPrompt: textContent
                    )
                }
            }
        }

        // Some gateways return multimodal content parts instead of message.images.
        if let parts = message["content"] as? [[String: Any]] {
            var notes: [String] = []
            var foundData: Data? = nil
            for part in parts {
                if foundData == nil, let decoded = try await decodeOpenRouterImageItem(part) {
                    foundData = decoded
                } else if let text = (part["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !text.isEmpty {
                    notes.append(text)
                }
            }
            if let foundData {
                let note = notes.joined(separator: "\n").nilIfEmpty
                return GeneratedImagePayload(
                    imageData: foundData,
                    providerName: LCAgentProviderKind.openRouter.displayName,
                    modelID: modelID,
                    revisedPrompt: note
                )
            }
        }

        let suffix = textContent.map { " Model note: \($0)" } ?? ""
        throw LCAgentError.networkError(
            "OpenRouter (\(modelID)) did not return any image in choices[0].message.images.\(suffix)"
        )
    }

    private static func decodeOpenRouterImageItem(_ item: Any) async throws -> Data? {
        if let str = item as? String {
            return try await decodeImageStringOrURL(str)
        }
        guard let dict = item as? [String: Any] else { return nil }
        if let imageURLDict = dict["image_url"] as? [String: Any],
           let urlStr = imageURLDict["url"] as? String {
            return try await decodeImageStringOrURL(urlStr)
        }
        if let urlStr = (dict["image_url"] as? String) ?? (dict["url"] as? String) {
            return try await decodeImageStringOrURL(urlStr)
        }
        if let b64 = (dict["b64_json"] as? String) ?? (dict["data"] as? String) {
            let cleaned = stripDataURLPrefix(b64)
            return Data(base64Encoded: cleaned, options: [.ignoreUnknownCharacters])
        }
        return nil
    }

    private static func decodeImageStringOrURL(_ raw: String) async throws -> Data? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("data:image/") {
            let cleanB64 = stripDataURLPrefix(trimmed)
            return Data(base64Encoded: cleanB64, options: [.ignoreUnknownCharacters])
        }
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
            return try await fetchValidatedExternalImage(urlString: trimmed)
        }
        return Data(base64Encoded: trimmed, options: [.ignoreUnknownCharacters])
    }

    // MARK: - Image Validation, Disk Persistence & Chat-Safe Encoding

    private static func finalizeAndPersistImage(
        _ payload: GeneratedImagePayload
    ) throws -> LCAgentToolExecutionOutcome {
        guard let uiImage = UIImage(data: payload.imageData) else {
            throw LCAgentError.networkError(
                "Generated payload from \(payload.providerName) (\(payload.modelID)) could not be decoded as a valid image."
            )
        }

        let pixelWidth = Int((uiImage.size.width * uiImage.scale).rounded())
        let pixelHeight = Int((uiImage.size.height * uiImage.scale).rounded())

        // Persist full-resolution PNG to AgentData/GeneratedImages/img_<timestamp>.png.
        let outputDir = LCPath.agentDataPath.appendingPathComponent("GeneratedImages", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        let timestampMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let suffix = String(UUID().uuidString.prefix(6)).lowercased()
        let fileURL = outputDir.appendingPathComponent("img_\(timestampMs)_\(suffix).png")

        let isAlreadyPNG = payload.imageData.starts(with: [0x89, 0x50, 0x4E, 0x47])
        let fullResData = isAlreadyPNG ? payload.imageData : (uiImage.pngData() ?? payload.imageData)
        try fullResData.write(to: fileURL, options: [.atomic])

        // Produce a chat-sized JPEG/PNG (max 1600px / <= 1.5 MB base64) so session JSON stays Jetsam-safe.
        let chatImageData = encodeChatSizedImage(uiImage, originalData: fullResData)
        let chatBase64 = chatImageData.base64EncodedString()

        var lines: [String] = [
            "Generated image successfully.",
            "Provider: \(payload.providerName)",
            "Model: \(payload.modelID)",
            "Dimensions: \(pixelWidth)x\(pixelHeight)",
            "Saved: \(fileURL.path)"
        ]
        if let revised = payload.revisedPrompt, !revised.isEmpty {
            lines.append("Revised prompt / notes: \(revised)")
        }

        return LCAgentToolExecutionOutcome(
            content: lines.joined(separator: "\n"),
            isError: false,
            imageBase64: chatBase64
        )
    }

    private static func encodeChatSizedImage(_ image: UIImage, originalData: Data) -> Data {
        let pixelSize = CGSize(
            width: image.size.width * image.scale,
            height: image.size.height * image.scale
        )
        let maxSide = max(pixelSize.width, pixelSize.height)

        let workingImage: UIImage
        if maxSide > maxChatImageDimension && maxSide > 0 {
            let ratio = maxChatImageDimension / maxSide
            let targetSize = CGSize(
                width: max(1, (pixelSize.width * ratio).rounded()),
                height: max(1, (pixelSize.height * ratio).rounded())
            )
            workingImage = renderResized(image, pixelSize: targetSize)
        } else {
            if originalData.count <= maxChatImageBinaryBytes {
                return originalData
            }
            workingImage = image
        }

        if let png = workingImage.pngData(), png.count <= maxChatImageBinaryBytes {
            return png
        }

        for quality in [0.88, 0.78, 0.65, 0.50, 0.35] as [CGFloat] {
            if let jpeg = workingImage.jpegData(compressionQuality: quality),
               jpeg.count <= maxChatImageBinaryBytes {
                return jpeg
            }
        }

        // Final downscale fallback if image is unusually high-entropy.
        let fallbackSide: CGFloat = 1_024
        let currentMax = max(workingImage.size.width * workingImage.scale, workingImage.size.height * workingImage.scale)
        let scaleFactor = currentMax > fallbackSide ? (fallbackSide / currentMax) : 1.0
        let compactSize = CGSize(
            width: max(1, (workingImage.size.width * workingImage.scale * scaleFactor).rounded()),
            height: max(1, (workingImage.size.height * workingImage.scale * scaleFactor).rounded())
        )
        let compactImage = renderResized(workingImage, pixelSize: compactSize)
        return compactImage.jpegData(compressionQuality: 0.65)
            ?? workingImage.jpegData(compressionQuality: 0.4)
            ?? originalData
    }

    private static func renderResized(_ image: UIImage, pixelSize: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: pixelSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: pixelSize))
        }
    }

    // MARK: - Networking, Auth & Formatting Helpers

    private static func performDataRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        do {
            let (data, response) = try await apiSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw LCAgentError.networkError("Received non-HTTP response from image provider.")
            }
            return (data, httpResponse)
        } catch let error as URLError where error.code == .cancelled {
            throw LCAgentError.cancelled
        } catch let error as LCAgentError {
            throw error
        } catch {
            throw LCAgentError.networkError(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    private static func fetchValidatedExternalImage(urlString: String) async throws -> Data {
        let validatedURL = try LCAgentWebTools.validateSafeExternalURL(urlString)
        var request = URLRequest(url: validatedURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 45
        request.setValue("image/*, application/octet-stream", forHTTPHeaderField: "Accept")

        try Task.checkCancellation()
        let (asyncBytes, response) = try await downloadSession.bytes(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw LCAgentError.networkError("Received non-HTTP response when downloading generated image.")
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw LCAgentError.httpError(
                httpResponse.statusCode,
                "Failed to download generated image from provider URL (HTTP \(httpResponse.statusCode))."
            )
        }
        if httpResponse.expectedContentLength > Int64(maxRemoteDownloadBytes) {
            throw LCAgentError.networkError("Generated image download exceeds the 12 MB safety limit.")
        }

        var buffer = Data()
        buffer.reserveCapacity(min(maxRemoteDownloadBytes, 512 * 1024))
        for try await byte in asyncBytes {
            try Task.checkCancellation()
            buffer.append(byte)
            if buffer.count > maxRemoteDownloadBytes {
                throw LCAgentError.networkError("Generated image download exceeded the 12 MB safety limit.")
            }
        }
        guard !buffer.isEmpty else {
            throw LCAgentError.networkError("Downloaded image file was empty.")
        }
        return buffer
    }

    private static func applyOpenAIStyleAuthHeaders(
        for provider: LCAgentProviderKind,
        config: LCAgentProviderConfig,
        to request: inout URLRequest
    ) throws {
        switch provider {
        case .openAI:
            guard let key = LCAgentKeychain.loadAPIKey(for: .openAI).map(LCAgentKeychain.sanitizeSecret),
                  !key.isEmpty else {
                throw LCAgentError.missingAPIKey(.openAI)
            }
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            let org = config.openAIOrganization.trimmingCharacters(in: .whitespacesAndNewlines)
            if !org.isEmpty {
                request.setValue(org, forHTTPHeaderField: "OpenAI-Organization")
            }
            let project = config.openAIProject.trimmingCharacters(in: .whitespacesAndNewlines)
            if !project.isEmpty {
                request.setValue(project, forHTTPHeaderField: "OpenAI-Project")
            }

        case .xAI:
            guard let key = LCAgentKeychain.loadAPIKey(for: .xAI).map(LCAgentKeychain.sanitizeSecret),
                  !key.isEmpty else {
                throw LCAgentError.missingAPIKey(.xAI)
            }
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        case .azureOpenAI:
            guard let key = LCAgentKeychain.loadAPIKey(for: .azureOpenAI).map(LCAgentKeychain.sanitizeSecret),
                  !key.isEmpty else {
                throw LCAgentError.missingAPIKey(.azureOpenAI)
            }
            if config.azureAuthMode == .bearer {
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            } else {
                request.setValue(key, forHTTPHeaderField: "api-key")
            }

        case .custom:
            switch config.customAuthMode {
            case .none, .awsSigV4:
                break
            case .oauthPKCE:
                if let token = LCAgentKeychain.loadOAuthToken(account: "custom").map(LCAgentKeychain.sanitizeSecret),
                   !token.isEmpty {
                    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                }
            case .bearer:
                if let key = LCAgentKeychain.loadAPIKey(for: .custom).map(LCAgentKeychain.sanitizeSecret),
                   !key.isEmpty {
                    request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                }
            case .xAPIKey:
                if let key = LCAgentKeychain.loadAPIKey(for: .custom).map(LCAgentKeychain.sanitizeSecret),
                   !key.isEmpty {
                    request.setValue(key, forHTTPHeaderField: "x-api-key")
                }
            case .customHeader:
                if let key = LCAgentKeychain.loadAPIKey(for: .custom).map(LCAgentKeychain.sanitizeSecret),
                   !key.isEmpty {
                    let headerName = LCAgentKeychain.sanitizeHeaderName(
                        config.customAuthHeaderName,
                        fallback: "X-API-Key"
                    )
                    request.setValue(key, forHTTPHeaderField: headerName)
                }
            }

        default:
            break
        }
    }

    private static func applyExtraHeaders(
        for provider: LCAgentProviderKind,
        config: LCAgentProviderConfig,
        to request: inout URLRequest
    ) {
        guard let extraHeaders = config.extraHeadersByProvider[provider.rawValue], !extraHeaders.isEmpty else {
            return
        }
        for header in extraHeaders {
            let name = LCAgentKeychain.sanitizeHeaderName(header.name, fallback: "")
            guard !name.isEmpty else { continue }
            let cleanedValue = String(
                header.value.unicodeScalars.filter { scalar in
                    scalar != "\r" && scalar != "\n" && !CharacterSet.controlCharacters.contains(scalar)
                }
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedValue.isEmpty else { continue }
            request.setValue(cleanedValue, forHTTPHeaderField: name)
        }
    }

    private static func normalizeAspectRatio(_ raw: String?, fallbackSize: String?) -> String {
        if let raw, ["1:1", "16:9", "9:16", "4:3", "3:4"].contains(raw) {
            return raw
        }
        switch fallbackSize {
        case "1536x1024":
            return "16:9"
        case "1024x1536":
            return "9:16"
        default:
            return "1:1"
        }
    }

    private static func normalizeSize(_ raw: String?, fallbackAspectRatio: String) -> String {
        if let raw, ["1024x1024", "1536x1024", "1024x1536"].contains(raw) {
            return raw
        }
        switch fallbackAspectRatio {
        case "16:9", "4:3":
            return "1536x1024"
        case "9:16", "3:4":
            return "1024x1536"
        default:
            return "1024x1024"
        }
    }

    private static func stripDataURLPrefix(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("data:"),
           let commaIdx = trimmed.firstIndex(of: ",") {
            return String(trimmed[trimmed.index(after: commaIdx)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    private static func errorOutcome(_ message: String) -> LCAgentToolExecutionOutcome {
        let scrubbed = LCAgentKeychain.scrubSecrets(from: message)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return LCAgentToolExecutionOutcome(
            content: scrubbed.isEmpty ? "Image generation failed." : scrubbed,
            isError: true
        )
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
