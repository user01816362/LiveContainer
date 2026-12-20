//
//  LCAgentLLMClient+ModelCatalogParsing.swift
//  LiveContainerSwiftUI
//
//  Model catalog response parsers and modality/capability heuristic classifiers.
//

import Foundation

extension LCAgentLLMClient {
    static func parseModelListResponse(
        data: Data,
        provider: LCAgentProviderKind,
        wireFormat: LCAgentWireFormat
    ) -> [LCAgentModelOption] {
        guard let parsedJSON = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }

        let fallbackLookup = Dictionary(
            uniqueKeysWithValues: provider.fallbackModels.map { ($0.id, $0) }
        )

        if wireFormat == .geminiNative {
            guard let root = parsedJSON as? [String: Any],
                  let rawModels = root["models"] as? [[String: Any]] else {
                return []
            }
            let mapped: [LCAgentModelOption] = rawModels.compactMap { item -> LCAgentModelOption? in
                guard let fullName = item["name"] as? String else { return nil }
                if let methods = item["supportedGenerationMethods"] as? [String],
                   !methods.contains("generateContent") {
                    return nil
                }
                let cleanID = fullName.hasPrefix("models/") ? String(fullName.dropFirst("models/".count)) : fullName
                guard !cleanID.isEmpty else { return nil }
                let lower = cleanID.lowercased()
                let displayName = (item["displayName"] as? String) ?? fallbackLookup[cleanID]?.displayName ?? cleanID
                let inputLimit = intValue(item["inputTokenLimit"]) ?? fallbackLookup[cleanID]?.contextWindow ?? 1_048_576
                let outputLimit = intValue(item["outputTokenLimit"]) ?? fallbackLookup[cleanID]?.maxOutputTokens
                let supportsImageGen = lower.contains("-image")
                    || lower.contains("image-preview")
                    || lower.contains("nano-banana")
                let isModernGeminiMultimodal = lower.contains("gemini-1.5")
                    || lower.contains("gemini-2.0")
                    || lower.contains("gemini-2.5")
                    || lower.contains("gemini-3")
                    || lower.contains("gemini-4")
                let jsonThinking = (item["thinking"] as? Bool) == true
                let supportsThinking: Bool
                if supportsImageGen && !lower.contains("gemini-3") {
                    supportsThinking = jsonThinking
                } else {
                    supportsThinking = jsonThinking
                        || lower.contains("2.5")
                        || lower.contains("thinking")
                        || lower.contains("gemini-3")
                        || lower.contains("gemini-4")
                        || (lower.contains("pro") && !lower.contains("1.0"))
                }
                let supportsVision = isModernGeminiMultimodal
                    || supportsImageGen
                    || lower.contains("vision")
                    || (fallbackLookup[cleanID]?.supportsVision ?? false)
                let supportsAudio = isModernGeminiMultimodal && !supportsImageGen
                let supportsVideo = isModernGeminiMultimodal && !supportsImageGen
                let supportsDocuments = isModernGeminiMultimodal && !supportsImageGen
                let supportsTools = !supportsImageGen && !lower.contains("gemma")
                return LCAgentModelOption(
                    id: cleanID,
                    displayName: displayName,
                    provider: provider,
                    contextWindow: inputLimit,
                    supportsThinking: supportsThinking,
                    supportsVision: supportsVision,
                    supportsText: true,
                    supportsAudio: supportsAudio,
                    supportsVideo: supportsVideo,
                    supportsDocuments: supportsDocuments,
                    supportsImageGeneration: supportsImageGen,
                    supportsTools: supportsTools,
                    maxOutputTokens: outputLimit
                )
            }
            return deduplicateModels(mapped)
        }

        // Support {data: [...]}, {models: [...]}, top-level [...], and string arrays ["model-id", ...].
        var rawItems: [Any] = []
        if let root = parsedJSON as? [String: Any] {
            if let dataArray = root["data"] as? [Any] {
                rawItems = dataArray
            } else if let modelsArray = root["models"] as? [Any] {
                rawItems = modelsArray
            }
        } else if let array = parsedJSON as? [Any] {
            rawItems = array
        }

        guard !rawItems.isEmpty else { return [] }

        struct ParsedEntry {
            let option: LCAgentModelOption
            let created: Int
        }

        var entries: [ParsedEntry] = rawItems.compactMap { element -> ParsedEntry? in
            if let idString = element as? String {
                let id = idString.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty else { return nil }
                if let known = fallbackLookup[id] {
                    return ParsedEntry(option: known, created: 0)
                }
                return ParsedEntry(
                    option: makeHeuristicModelOption(id: id, displayName: id, provider: provider, contextWindow: nil),
                    created: 0
                )
            }

            guard let item = element as? [String: Any] else { return nil }
            let rawID = (item["id"] as? String)
                ?? (item["model"] as? String)
                ?? (item["name"] as? String)
            guard let id = rawID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                return nil
            }

            let created = intValue(item["created"]) ?? intValue(item["created_at"]) ?? 0

            if provider == .openRouter {
                let displayName = (item["name"] as? String)
                    ?? (item["display_name"] as? String)
                    ?? fallbackLookup[id]?.displayName
                    ?? id
                let topProvider = item["top_provider"] as? [String: Any]
                let contextWindow = intValue(topProvider?["context_length"])
                    ?? intValue(item["context_length"])
                    ?? fallbackLookup[id]?.contextWindow
                    ?? defaultContextWindow(for: id, provider: provider)
                let maxOutputTokens = intValue(topProvider?["max_completion_tokens"])
                    ?? intValue(item["max_completion_tokens"])
                    ?? fallbackLookup[id]?.maxOutputTokens
                let architecture = item["architecture"] as? [String: Any]
                let inputModalities = (architecture?["input_modalities"] as? [String])?.map { $0.lowercased() } ?? []
                let outputModalities = (architecture?["output_modalities"] as? [String])?.map { $0.lowercased() } ?? []
                let modalityString = (architecture?["modality"] as? String)?.lowercased() ?? ""
                let modalityParts = modalityString.components(separatedBy: "->")
                let inputModalityStr = modalityParts.first ?? modalityString
                let outputModalityStr = modalityParts.count > 1 ? modalityParts[1] : ""

                let hasExplicitInputModalities = !inputModalities.isEmpty
                let supportsText = hasExplicitInputModalities
                    ? inputModalities.contains("text")
                    : true
                let supportsVision = hasExplicitInputModalities
                    ? inputModalities.contains("image")
                    : (inputModalityStr.contains("image") || heuristicSupportsVision(for: id))
                let supportsAudio = hasExplicitInputModalities
                    ? inputModalities.contains("audio")
                    : (inputModalityStr.contains("audio") || heuristicSupportsAudio(for: id))
                let supportsVideo = hasExplicitInputModalities
                    ? inputModalities.contains("video")
                    : (inputModalityStr.contains("video") || heuristicSupportsVideo(for: id))
                let supportsDocuments = hasExplicitInputModalities
                    ? (inputModalities.contains("file") || inputModalities.contains("document"))
                    : heuristicSupportsDocuments(for: id)
                let supportsImageGen = !outputModalities.isEmpty
                    ? outputModalities.contains("image")
                    : (outputModalityStr.contains("image") || heuristicSupportsImageGeneration(for: id))

                let supportedParams = (item["supported_parameters"] as? [String])?.map { $0.lowercased() } ?? []
                let supportsThinking = supportedParams.contains("reasoning")
                    || supportedParams.contains("include_reasoning")
                    || heuristicSupportsThinking(for: id)
                let supportsTools = !supportedParams.isEmpty
                    ? (supportedParams.contains("tools") || supportedParams.contains("tool_choice"))
                    : heuristicSupportsTools(for: id, provider: provider)

                return ParsedEntry(
                    option: LCAgentModelOption(
                        id: id,
                        displayName: displayName,
                        provider: provider,
                        contextWindow: contextWindow,
                        supportsThinking: supportsThinking,
                        supportsVision: supportsVision,
                        supportsText: supportsText,
                        supportsAudio: supportsAudio,
                        supportsVideo: supportsVideo,
                        supportsDocuments: supportsDocuments,
                        supportsImageGeneration: supportsImageGen,
                        supportsTools: supportsTools,
                        maxOutputTokens: maxOutputTokens
                    ),
                    created: created
                )
            }

            let topProvider = item["top_provider"] as? [String: Any]
            let parsedContext = intValue(item["context_length"])
                ?? intValue(item["context_window"])
                ?? intValue(item["max_model_len"])
                ?? intValue(item["max_context_length"])
                ?? intValue(item["inputTokenLimit"])
                ?? intValue(topProvider?["context_length"])
            let parsedMaxOutput = intValue(item["max_output_tokens"])
                ?? intValue(item["max_completion_tokens"])
                ?? intValue(item["outputTokenLimit"])
                ?? intValue(topProvider?["max_completion_tokens"])

            let capabilities = item["capabilities"] as? [String: Any]
            let explicitVision = capabilities?["vision"] as? Bool
            let explicitAudio = capabilities?["audio"] as? Bool
            let explicitFunctionCalling = capabilities?["function_calling"] as? Bool

            if let known = fallbackLookup[id],
               parsedContext == nil,
               explicitVision == nil,
               explicitFunctionCalling == nil {
                return ParsedEntry(option: known, created: created)
            }

            let displayName = (item["display_name"] as? String)
                ?? (item["displayName"] as? String)
                ?? (item["name"] as? String)
                ?? fallbackLookup[id]?.displayName
                ?? id

            let baseOption = makeHeuristicModelOption(
                id: id,
                displayName: displayName,
                provider: provider,
                contextWindow: parsedContext ?? fallbackLookup[id]?.contextWindow,
                maxOutputTokens: parsedMaxOutput ?? fallbackLookup[id]?.maxOutputTokens
            )
            let option: LCAgentModelOption
            if explicitVision != nil || explicitAudio != nil || explicitFunctionCalling != nil {
                option = LCAgentModelOption(
                    id: baseOption.id,
                    displayName: baseOption.displayName,
                    provider: baseOption.provider,
                    contextWindow: baseOption.contextWindow,
                    supportsThinking: baseOption.supportsThinking,
                    supportsVision: explicitVision ?? baseOption.supportsVision,
                    supportsText: baseOption.supportsText,
                    supportsAudio: explicitAudio ?? baseOption.supportsAudio,
                    supportsVideo: baseOption.supportsVideo,
                    supportsDocuments: baseOption.supportsDocuments,
                    supportsImageGeneration: baseOption.supportsImageGeneration,
                    supportsTools: explicitFunctionCalling ?? baseOption.supportsTools,
                    maxOutputTokens: baseOption.maxOutputTokens
                )
            } else {
                option = baseOption
            }
            return ParsedEntry(option: option, created: created)
        }

        if provider == .openAI || provider == .azureOpenAI {
            let excludedSubstrings = [
                "embedding",
                "whisper",
                "tts",
                "dall-e",
                "moderation",
                "omni-moderation",
                "babbage",
                "davinci",
                "realtime",
                "transcribe",
                "sora",
                "audio-preview",
                "gpt-image"
            ]
            let filtered = entries.filter { entry in
                let lower = entry.option.id.lowercased()
                return !excludedSubstrings.contains(where: { lower.contains($0) })
            }
            if !filtered.isEmpty {
                entries = filtered
            }
            entries.sort { lhs, rhs in
                if lhs.created != rhs.created {
                    return lhs.created > rhs.created
                }
                return lhs.option.id < rhs.option.id
            }
        } else if provider == .groq {
            let excludedSubstrings = ["whisper", "playai-tts", "guard", "prompt-guard"]
            let filtered = entries.filter { entry in
                let lower = entry.option.id.lowercased()
                return !excludedSubstrings.contains(where: { lower.contains($0) })
            }
            if !filtered.isEmpty {
                entries = filtered
            }
        } else if provider == .mistral {
            let excludedSubstrings = ["embed", "moderation", "ocr"]
            let filtered = entries.filter { entry in
                let lower = entry.option.id.lowercased()
                return !excludedSubstrings.contains(where: { lower.contains($0) })
            }
            if !filtered.isEmpty {
                entries = filtered
            }
        } else if provider == .xAI {
            let excludedSubstrings = ["grok-2-image", "imagine"]
            let filtered = entries.filter { entry in
                let lower = entry.option.id.lowercased()
                return !excludedSubstrings.contains(where: { lower.contains($0) })
            }
            if !filtered.isEmpty {
                entries = filtered
            }
        }

        return deduplicateModels(entries.map(\.option))
    }

    static func parseOllamaTagsResponse(
        data: Data,
        provider: LCAgentProviderKind
    ) -> [LCAgentModelOption] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let models = root["models"] as? [[String: Any]] else {
            return []
        }

        return models.compactMap { item -> LCAgentModelOption? in
            let rawID = (item["name"] as? String) ?? (item["model"] as? String)
            guard let id = rawID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                return nil
            }
            let details = item["details"] as? [String: Any]
            let paramSize = (details?["parameter_size"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName: String
            if let paramSize, !paramSize.isEmpty, !id.lowercased().contains(paramSize.lowercased()) {
                displayName = "\(id) (\(paramSize))"
            } else {
                displayName = id
            }
            let contextWindow = intValue(item["context_length"])
                ?? intValue(details?["context_length"])
                ?? defaultContextWindow(for: id, provider: provider)
            return makeHeuristicModelOption(
                id: id,
                displayName: displayName,
                provider: provider,
                contextWindow: contextWindow
            )
        }
    }

    private static func makeHeuristicModelOption(
        id: String,
        displayName: String,
        provider: LCAgentProviderKind,
        contextWindow: Int?,
        maxOutputTokens: Int? = nil
    ) -> LCAgentModelOption {
        LCAgentModelOption(
            id: id,
            displayName: displayName,
            provider: provider,
            contextWindow: contextWindow ?? defaultContextWindow(for: id, provider: provider),
            supportsThinking: heuristicSupportsThinking(for: id),
            supportsVision: heuristicSupportsVision(for: id),
            supportsText: true,
            supportsAudio: heuristicSupportsAudio(for: id),
            supportsVideo: heuristicSupportsVideo(for: id),
            supportsDocuments: heuristicSupportsDocuments(for: id),
            supportsImageGeneration: heuristicSupportsImageGeneration(for: id),
            supportsTools: heuristicSupportsTools(for: id, provider: provider),
            maxOutputTokens: maxOutputTokens
        )
    }

    static func heuristicSupportsThinking(for id: String) -> Bool {
        let lower = id.lowercased()
        if isImageGenerationModelID(id) && !lower.contains("gemini-3") {
            return false
        }
        if isOpenAIReasoningModel(id) {
            return true
        }
        return lower.contains("reasoner")
            || lower.contains("r1")
            || lower.contains("claude-sonnet-4")
            || lower.contains("claude-opus-4")
            || lower.contains("claude-haiku-4")
            || lower.contains("claude-3-7")
            || lower.contains("claude-5")
            || lower.contains("gemini-2.5")
            || lower.contains("gemini-3")
            || lower.contains("gemini-4")
            || lower.contains("thinking")
            || lower.contains("qwq")
            || lower.contains("magistral")
    }

    static func heuristicSupportsVision(for id: String) -> Bool {
        let lower = id.lowercased()
        let bare = bareModelName(id)

        // Explicitly text-only models that would otherwise match broader family prefixes.
        if bare == "o3-mini" || bare.hasPrefix("o3-mini-")
            || bare == "o1-mini" || bare.hasPrefix("o1-mini-")
            || bare == "o1-preview" || bare.hasPrefix("o1-preview-")
            || bare.contains("deepseek-chat")
            || bare.contains("deepseek-reasoner")
            || bare.contains("deepseek-r1")
            || bare.contains("deepseek-v3")
            || bare.contains("qwen2.5-coder")
            || bare.contains("qwen-2.5-coder")
            || bare.contains("codestral")
            || bare.contains("gpt-oss") {
            return false
        }

        return lower.contains("claude-3")
            || lower.contains("claude-sonnet-4")
            || lower.contains("claude-opus-4")
            || lower.contains("claude-haiku-4")
            || lower.contains("claude-4")
            || lower.contains("claude-5")
            || lower.contains("gpt-4")
            || lower.contains("gpt-5")
            || bare == "o1" || bare.hasPrefix("o1-")
            || bare == "o3" || bare.hasPrefix("o3-")
            || bare == "o4" || bare.hasPrefix("o4-")
            || lower.contains("gemini")
            || lower.contains("grok-4")
            || lower.contains("grok-2-vision")
            || lower.contains("pixtral")
            || lower.contains("nova-pro")
            || lower.contains("nova-lite")
            || lower.contains("nova-premier")
            || lower.contains("nova-2")
            || lower.contains("llama-3.2-11b")
            || lower.contains("llama-3.2-90b")
            || lower.contains("llama-4")
            || lower.contains("llama4")
            || lower.contains("vision")
            || lower.contains("llava")
            || lower.contains("-vl")
            || lower.contains("vl-")
            || lower.contains("vl:")
            || lower.contains("omni")
    }

    static func heuristicSupportsAudio(for id: String) -> Bool {
        let lower = id.lowercased()
        if isImageGenerationModelID(id) {
            return false
        }
        if lower.contains("gemini-1.5")
            || lower.contains("gemini-2.0")
            || lower.contains("gemini-2.5")
            || lower.contains("gemini-3")
            || lower.contains("gemini-4") {
            return true
        }
        return lower.contains("gpt-4o-audio")
            || lower.contains("gpt-audio")
            || lower.contains("voxtral")
            || lower.contains("qwen2.5-omni")
            || lower.contains("qwen3-omni")
            || lower.contains("audio")
    }

    static func heuristicSupportsVideo(for id: String) -> Bool {
        let lower = id.lowercased()
        if isImageGenerationModelID(id) {
            return false
        }
        if lower.contains("gemini-1.5")
            || lower.contains("gemini-2.0")
            || lower.contains("gemini-2.5")
            || lower.contains("gemini-3")
            || lower.contains("gemini-4") {
            return true
        }
        return lower.contains("nova-pro")
            || lower.contains("nova-lite")
            || lower.contains("nova-premier")
            || lower.contains("nova-2")
            || lower.contains("qwen2.5-vl")
            || lower.contains("qwen3-vl")
            || lower.contains("qwen2.5-omni")
            || lower.contains("qwen3-omni")
    }

    static func heuristicSupportsDocuments(for id: String) -> Bool {
        let lower = id.lowercased()
        let bare = bareModelName(id)
        if isImageGenerationModelID(id) {
            return false
        }
        if bare == "o3-mini" || bare.hasPrefix("o3-mini-")
            || bare == "o1-mini" || bare.hasPrefix("o1-mini-")
            || bare == "o1-preview" {
            return false
        }
        return lower.contains("claude-3-5")
            || lower.contains("claude-3.5")
            || lower.contains("claude-3-7")
            || lower.contains("claude-3.7")
            || lower.contains("claude-sonnet-4")
            || lower.contains("claude-opus-4")
            || lower.contains("claude-haiku-4")
            || lower.contains("claude-4")
            || lower.contains("claude-5")
            || lower.contains("gemini-1.5")
            || lower.contains("gemini-2.0")
            || lower.contains("gemini-2.5")
            || lower.contains("gemini-3")
            || lower.contains("gemini-4")
            || lower.contains("gpt-4o")
            || lower.contains("gpt-4.1")
            || lower.contains("gpt-5")
            || bare == "o3" || bare.hasPrefix("o3-")
            || bare == "o4" || bare.hasPrefix("o4-")
            || lower.contains("nova-pro")
            || lower.contains("nova-lite")
            || lower.contains("nova-premier")
            || lower.contains("nova-2")
            || lower.contains("grok-4")
    }

    static func heuristicSupportsImageGeneration(for id: String) -> Bool {
        isImageGenerationModelID(id)
    }

    static func heuristicSupportsTools(for id: String, provider: LCAgentProviderKind) -> Bool {
        if provider == .appleFoundationModels {
            return false
        }
        let bare = bareModelName(id)
        if bare == "o1-mini" || bare == "o1-preview" {
            return false
        }
        if isImageGenerationModelID(id) {
            return false
        }
        if bare.hasPrefix("gemma") && !bare.contains("functiongemma") {
            return false
        }
        return true
    }

    static func intValue(_ raw: Any?) -> Int? {
        if let intVal = raw as? Int {
            return intVal
        }
        if let doubleVal = raw as? Double,
           doubleVal.isFinite,
           doubleVal >= -9223372036854775808.0,
           doubleVal < 9223372036854775808.0 {
            return Int(doubleVal)
        }
        if let num = raw as? NSNumber {
            return num.intValue
        }
        if let str = raw as? String {
            return Int(str.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    static func doubleValue(_ raw: Any?) -> Double? {
        if let doubleVal = raw as? Double, doubleVal.isFinite {
            return doubleVal
        }
        if let intVal = raw as? Int {
            return Double(intVal)
        }
        if let num = raw as? NSNumber {
            let d = num.doubleValue
            return d.isFinite ? d : nil
        }
        if let str = raw as? String,
           let d = Double(str.trimmingCharacters(in: .whitespacesAndNewlines)),
           d.isFinite {
            return d
        }
        return nil
    }

    static func defaultContextWindow(for modelID: String, provider: LCAgentProviderKind) -> Int {
        let lower = modelID.lowercased()
        if lower.contains("gemini") { return 1_048_576 }
        if lower.contains("gpt-4.1") { return 1_000_000 }
        if lower.contains("gpt-5") { return 400_000 }
        if lower.contains("nova") { return 300_000 }
        if lower.contains("grok-4") || lower.contains("codestral") { return 256_000 }
        if lower.contains("claude") || lower.contains("o3") || lower.contains("o4") { return 200_000 }
        if lower.contains("grok-3") { return 131_072 }
        if provider == .openAI || provider == .azureOpenAI { return 128_000 }
        return 128_000
    }
}
