//
//  LCAgentLLMClient+AppleFM.swift
//  LiveContainerSwiftUI
//
//  Apple Foundation Models on-device streaming adapter and transcript builder.
//

import Foundation

#if canImport(FoundationModels)
import FoundationModels
#endif

extension LCAgentLLMClient {
    // MARK: - 4. Apple FoundationModels (On-Device)

    static func streamAppleFoundationModels(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation,
        outerTracker: StreamDeltaTracker? = nil
    ) async throws {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            let model = SystemLanguageModel.default
            switch model.availability {
            case .available:
                break
            case .unavailable(let reason):
                throw LCAgentError.appleOnDeviceUnavailable(appleUnavailableDescription(for: reason))
            }

            let instructionsText = buildAppleInstructions(systemPrompt: splitSystemPrompt(systemPrompt).joinedPlain, tools: tools)
            let promptText = buildAppleTranscriptPrompt(messages: messages)

            let session = LanguageModelSession(
                model: model,
                instructions: Instructions(instructionsText)
            )

            var accumulated = ""
            var usage = LCAgentTokenUsage()

            do {
                let responseStream = session.streamResponse(to: Prompt(promptText))
                for try await snapshot in responseStream {
                    try Task.checkCancellation()
                    let current = snapshot.content
                    if current.count > accumulated.count && current.hasPrefix(accumulated) {
                        let delta = String(current.dropFirst(accumulated.count))
                        if !delta.isEmpty {
                            outerTracker?.markVisibleDelta()
                            continuation.yield(.textDelta(delta))
                        }
                    } else if current != accumulated {
                        let shared = current.commonPrefix(with: accumulated)
                        let delta = String(current.dropFirst(shared.count))
                        if !delta.isEmpty {
                            outerTracker?.markVisibleDelta()
                            continuation.yield(.textDelta(delta))
                        }
                    }
                    accumulated = current

                    if #available(iOS 27.0, macOS 27.0, *) {
                        usage = LCAgentTokenUsage(
                            inputTokens: snapshot.usage.input.totalTokenCount,
                            outputTokens: snapshot.usage.output.totalTokenCount,
                            cachedTokens: snapshot.usage.input.cachedTokenCount
                        )
                    }
                }
            } catch is CancellationError {
                throw LCAgentError.cancelled
            } catch {
                if #available(iOS 27.0, macOS 27.0, *) {
                    if let lmError = error as? LanguageModelError, case .contextSizeExceeded = lmError {
                        throw LCAgentError.contextWindowExceeded
                    }
                }
                throw LCAgentError.appleOnDeviceUnavailable(error.localizedDescription)
            }

            let blocks: [LCAgentContentBlock] = accumulated.isEmpty ? [] : [.text(accumulated)]
            continuation.yield(.completedTurn(blocks: blocks, usage: usage, stopReason: "end_turn"))
            return
        }
        #endif
        throw LCAgentError.appleOnDeviceUnavailable("Apple FoundationModels requires iOS 26.0+ on an Apple Intelligence-capable device.")
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, macOS 26.0, *)
    static func appleUnavailableDescription(
        for reason: SystemLanguageModel.Availability.UnavailableReason
    ) -> String {
        switch reason {
        case .deviceNotEligible:
            return "This device does not support Apple Intelligence on-device models."
        case .appleIntelligenceNotEnabled:
            return "Apple Intelligence is turned off. Enable it in Settings to use on-device models."
        case .modelNotReady:
            return "Apple Intelligence on-device model assets are still downloading or preparing."
        @unknown default:
            return "Apple Intelligence on-device model is currently unavailable."
        }
    }
    #endif

    private static func buildAppleInstructions(
        systemPrompt: String,
        tools: [LCAgentToolDefinition]
    ) -> String {
        var parts: [String] = []
        let trimmedSystem = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSystem.isEmpty {
            parts.append(trimmedSystem)
        }
        if !tools.isEmpty {
            let names = tools.map(\.name).joined(separator: ", ")
            parts.append("Note: You are running in Apple On-Device mode. Available workspace tools (\(names)) cannot be invoked directly; provide direct, concise guidance and code.")
        }
        return parts.joined(separator: "\n\n")
    }

    private static func buildAppleTranscriptPrompt(messages: [LCAgentMessage]) -> String {
        let lines: [String] = messages.compactMap { message in
            var segments: [String] = []
            for block in message.blocks {
                switch block {
                case .text(let text) where !text.isEmpty:
                    segments.append(text)
                case .toolUse(let call):
                    segments.append("[Tool Call \(call.name): \(call.inputJSON)]")
                case .toolResult(let payload):
                    segments.append("[Tool Result \(payload.name): \(payload.content)]")
                case .image(_, let mimeType, let caption):
                    let trimmedCaption = caption?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let label = (trimmedCaption?.isEmpty == false) ? trimmedCaption! : mimeType
                    segments.append("[Attached image: \(label)]")
                case .text, .thinking, .providerReasoning:
                    break
                }
            }
            guard !segments.isEmpty else { return nil }
            let prefix: String
            switch message.role {
            case .user: prefix = "User"
            case .assistant: prefix = "Assistant"
            case .tool: prefix = "Tool"
            }
            return "\(prefix): \(segments.joined(separator: "\n"))"
        }
        return lines.joined(separator: "\n\n")
    }
}
