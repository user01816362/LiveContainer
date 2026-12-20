//
//  LCMessageNormalizer.swift
//  LiveContainerSwiftUI
//
//  Pre-flight 3-pass message normalizer and rate-limit cooldown circuit breaker.
//

import CryptoKit
import Foundation

// MARK: - Pre-Flight Message Normalizer

enum LCMessageNormalizer {
    private static let base62Alphabet: [Character] = Array(
        "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
    )

    static func normalize(
        _ messages: [LCAgentMessage],
        config: LCAgentProviderConfig
    ) -> [LCAgentMessage] {
        let scrubbed = scrubMessages(messages)
        let repaired = repairOrphanToolCalls(scrubbed)
        if needsMistralToolIDRemap(config: config) {
            return remapMistralToolCallIDs(repaired)
        }
        return repaired
    }

    // MARK: Pass 1: UTF-16 Surrogate & Empty Block Scrubbing

    private static func scrubMessages(_ messages: [LCAgentMessage]) -> [LCAgentMessage] {
        var result: [LCAgentMessage] = []
        result.reserveCapacity(messages.count)

        for message in messages {
            var cleanedBlocks: [LCAgentContentBlock] = []
            cleanedBlocks.reserveCapacity(message.blocks.count)

            for block in message.blocks {
                switch block {
                case .text(let text):
                    let cleaned = scrubString(text)
                    if !cleaned.isEmpty {
                        cleanedBlocks.append(.text(cleaned))
                    }
                case .thinking(let thought):
                    let cleaned = scrubString(thought)
                    if !cleaned.isEmpty {
                        cleanedBlocks.append(.thinking(cleaned))
                    }
                case .toolUse(let call):
                    let cleanedInput = scrubString(call.inputJSON)
                    cleanedBlocks.append(
                        .toolUse(
                            LCAgentToolCall(
                                id: call.id,
                                name: call.name,
                                inputJSON: cleanedInput.isEmpty ? "{}" : cleanedInput,
                                thoughtSignature: call.thoughtSignature
                            )
                        )
                    )
                case .toolResult(let payload):
                    let cleanedContent = scrubString(payload.content)
                    cleanedBlocks.append(
                        .toolResult(
                            LCAgentToolResultPayload(
                                toolUseId: payload.toolUseId,
                                name: payload.name,
                                content: cleanedContent,
                                isError: payload.isError,
                                imageBase64: payload.imageBase64
                            )
                        )
                    )
                case .image(let dataBase64, let mimeType, let caption):
                    let cleanedCaption = caption.map(scrubString).flatMap { $0.isEmpty ? nil : $0 }
                    if !dataBase64.isEmpty || cleanedCaption != nil {
                        cleanedBlocks.append(
                            .image(dataBase64: dataBase64, mimeType: mimeType, caption: cleanedCaption)
                        )
                    }
                case .providerReasoning(let provider, let text, let signature, let opaqueData):
                    // Preserve signed/opaque reasoning payloads byte-for-byte (e.g. Anthropic signatures, OpenAI encrypted_content).
                    if signature != nil || opaqueData != nil {
                        cleanedBlocks.append(
                            .providerReasoning(
                                provider: provider,
                                text: text,
                                signature: signature,
                                opaqueData: opaqueData
                            )
                        )
                    } else if let text {
                        let cleaned = scrubString(text)
                        if !cleaned.isEmpty {
                            cleanedBlocks.append(
                                .providerReasoning(
                                    provider: provider,
                                    text: cleaned,
                                    signature: nil,
                                    opaqueData: nil
                                )
                            )
                        }
                    }
                }
            }

            guard !cleanedBlocks.isEmpty else { continue }
            result.append(
                LCAgentMessage(
                    id: message.id,
                    role: message.role,
                    blocks: cleanedBlocks,
                    createdAt: message.createdAt,
                    usage: message.usage,
                    attachedContextLabels: message.attachedContextLabels
                )
            )
        }

        return result
    }

    private static func scrubString(_ text: String) -> String {
        guard !text.isEmpty else { return text }

        // Remove lone UTF-16 surrogates (e.g. from bridged ObjC/JSON strings) while keeping valid surrogate pairs.
        let units = Array(text.utf16)
        var validUnits: [UInt16] = []
        validUnits.reserveCapacity(units.count)
        var idx = 0
        while idx < units.count {
            let unit = units[idx]
            if (0xD800...0xDBFF).contains(unit) {
                if idx + 1 < units.count, (0xDC00...0xDFFF).contains(units[idx + 1]) {
                    validUnits.append(unit)
                    validUnits.append(units[idx + 1])
                    idx += 2
                    continue
                }
                idx += 1
                continue
            } else if (0xDC00...0xDFFF).contains(unit) {
                idx += 1
                continue
            }
            validUnits.append(unit)
            idx += 1
        }

        let utf16Cleaned = String(decoding: validUnits, as: UTF16.self)

        // Strip NUL, disallowed C0 control chars (keeping \t, \n, \r), DEL (0x7F), and Unicode noncharacters.
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(utf16Cleaned.unicodeScalars.count)
        for scalar in utf16Cleaned.unicodeScalars {
            let value = scalar.value
            if value == 0x09 || value == 0x0A || value == 0x0D {
                scalars.append(scalar)
            } else if value < 0x20 || value == 0x7F || value == 0xFFFE || value == 0xFFFF {
                continue
            } else {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    // MARK: Pass 2: Orphan Tool Call Repair

    private static func repairOrphanToolCalls(_ messages: [LCAgentMessage]) -> [LCAgentMessage] {
        var repaired: [LCAgentMessage] = []
        repaired.reserveCapacity(messages.count)

        var i = 0
        while i < messages.count {
            let message = messages[i]

            guard message.role == .assistant else {
                // Strip any orphan .toolResult blocks that are not immediately preceded by a matching assistant .toolUse.
                let filteredBlocks = message.blocks.filter { block in
                    if case .toolResult = block { return false }
                    return true
                }
                if !filteredBlocks.isEmpty {
                    if filteredBlocks.count == message.blocks.count {
                        repaired.append(message)
                    } else {
                        repaired.append(
                            LCAgentMessage(
                                id: message.id,
                                role: message.role,
                                blocks: filteredBlocks,
                                createdAt: message.createdAt,
                                usage: message.usage,
                                attachedContextLabels: message.attachedContextLabels
                            )
                        )
                    }
                }
                i += 1
                continue
            }

            repaired.append(message)

            let toolCalls: [LCAgentToolCall] = message.blocks.compactMap { block in
                if case .toolUse(let call) = block { return call }
                return nil
            }
            guard !toolCalls.isEmpty else {
                i += 1
                continue
            }

            let expectedCallIDs = Set(toolCalls.map(\.id))

            // Collect all tool results from the immediately following tool/result messages
            // before the next plain user message, assistant message, or end of history,
            // stripping any unmatched or duplicate .toolResult blocks.
            var matchedResultIDs: Set<String> = []
            var j = i + 1
            while j < messages.count {
                let candidate = messages[j]
                let candidateHasToolResult = candidate.blocks.contains { block in
                    if case .toolResult = block { return true }
                    return false
                }
                let isToolResultTurn = (candidate.role == .tool)
                    || (candidate.role == .user && candidateHasToolResult)
                guard isToolResultTurn else {
                    break
                }

                var keptBlocks: [LCAgentContentBlock] = []
                keptBlocks.reserveCapacity(candidate.blocks.count)
                for block in candidate.blocks {
                    if case .toolResult(let payload) = block {
                        guard expectedCallIDs.contains(payload.toolUseId),
                              !matchedResultIDs.contains(payload.toolUseId) else {
                            continue
                        }
                        matchedResultIDs.insert(payload.toolUseId)
                        keptBlocks.append(block)
                    } else {
                        keptBlocks.append(block)
                    }
                }

                if !keptBlocks.isEmpty {
                    if keptBlocks.count == candidate.blocks.count {
                        repaired.append(candidate)
                    } else {
                        repaired.append(
                            LCAgentMessage(
                                id: candidate.id,
                                role: candidate.role,
                                blocks: keptBlocks,
                                createdAt: candidate.createdAt,
                                usage: candidate.usage,
                                attachedContextLabels: candidate.attachedContextLabels
                            )
                        )
                    }
                }
                j += 1
            }

            let missingCalls = toolCalls.filter { !matchedResultIDs.contains($0.id) }
            if !missingCalls.isEmpty {
                let syntheticBlocks: [LCAgentContentBlock] = missingCalls.map { call in
                    .toolResult(
                        LCAgentToolResultPayload(
                            toolUseId: call.id,
                            name: call.name,
                            content: "Tool execution was interrupted before completion.",
                            isError: true
                        )
                    )
                }
                repaired.append(LCAgentMessage(role: .tool, blocks: syntheticBlocks))
            }

            i = j
        }

        return repaired
    }

    // MARK: Pass 3: Mistral 9-Char Tool Call ID Bijective Remapper

    private static func needsMistralToolIDRemap(config: LCAgentProviderConfig) -> Bool {
        if config.activeProvider == .mistral {
            return true
        }
        if config.activeProvider == .custom || config.activeProvider == .openRouter {
            let lower = config.selectedModelID.lowercased()
            return lower.contains("mistral")
                || lower.contains("mixtral")
                || lower.contains("codestral")
                || lower.contains("devstral")
        }
        return false
    }

    private static func remapMistralToolCallIDs(_ messages: [LCAgentMessage]) -> [LCAgentMessage] {
        var forwardMap: [String: String] = [:]
        var usedMappedIDs: Set<String> = []

        func mapID(_ original: String) -> String {
            if let existing = forwardMap[original] {
                return existing
            }
            var salt = 0
            var candidate = deterministicBase62ID(from: original)
            while usedMappedIDs.contains(candidate) {
                salt += 1
                candidate = deterministicBase62ID(from: "\(original)#\(salt)")
            }
            forwardMap[original] = candidate
            usedMappedIDs.insert(candidate)
            return candidate
        }

        return messages.map { message in
            let remappedBlocks: [LCAgentContentBlock] = message.blocks.map { block in
                switch block {
                case .toolUse(let call):
                    return .toolUse(
                        LCAgentToolCall(
                            id: mapID(call.id),
                            name: call.name,
                            inputJSON: call.inputJSON,
                            thoughtSignature: call.thoughtSignature
                        )
                    )
                case .toolResult(let payload):
                    return .toolResult(
                        LCAgentToolResultPayload(
                            toolUseId: mapID(payload.toolUseId),
                            name: payload.name,
                            content: payload.content,
                            isError: payload.isError,
                            imageBase64: payload.imageBase64
                        )
                    )
                case .text, .thinking, .image, .providerReasoning:
                    return block
                }
            }
            return LCAgentMessage(
                id: message.id,
                role: message.role,
                blocks: remappedBlocks,
                createdAt: message.createdAt,
                usage: message.usage,
                attachedContextLabels: message.attachedContextLabels
            )
        }
    }

    private static func deterministicBase62ID(from input: String) -> String {
        let digest = Array(SHA256.hash(data: Data(input.utf8)))
        // 62^9 < 2^54 < 2^64, so 8 bytes of SHA-256 yield 9 deterministic Base62 chars.
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(digest[i])
        }
        var chars: [Character] = []
        chars.reserveCapacity(9)
        for _ in 0..<9 {
            let idx = Int(value % 62)
            chars.append(base62Alphabet[idx])
            value /= 62
        }
        return String(chars)
    }
}

// MARK: - Rate-Limit Cooldown Circuit Breaker

actor LCAgentModelCooldown {
    private var cooldowns: [String: Date] = [:]

    private static func key(provider: LCAgentProviderKind, modelId: String) -> String {
        "\(provider.rawValue)|\(modelId)"
    }

    func remainingCooldown(provider: LCAgentProviderKind, modelId: String, now: Date = Date()) -> TimeInterval? {
        cooldowns = cooldowns.filter { $0.value > now }
        guard let expiry = cooldowns[Self.key(provider: provider, modelId: modelId)] else {
            return nil
        }
        let remaining = expiry.timeIntervalSince(now)
        return remaining > 0 ? remaining : nil
    }

    func markRateLimited(
        provider: LCAgentProviderKind,
        modelId: String,
        duration: TimeInterval = 60,
        now: Date = Date()
    ) {
        let clamped = min(max(duration.isFinite ? duration : 60, 5), 600)
        let end = now.addingTimeInterval(clamped)
        let cacheKey = Self.key(provider: provider, modelId: modelId)
        if let existing = cooldowns[cacheKey], existing > end {
            cooldowns[cacheKey] = existing
        } else {
            cooldowns[cacheKey] = end
        }
    }
}
