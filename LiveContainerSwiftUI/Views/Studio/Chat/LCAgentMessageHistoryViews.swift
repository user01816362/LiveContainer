//
//  LCAgentMessageHistoryViews.swift
//  LiveContainerSwiftUI
//
//  Message history section, per-role message row, user bubble, assistant
//  message body, and assistant Markdown text card.
//

import SwiftUI
import UIKit

private struct LCAgentIndexedBlock: Identifiable {
    let id: String
    let block: LCAgentContentBlock
}

private struct LCAgentImageBlockItem: Identifiable {
    let id: String
    let dataBase64: String
    let mimeType: String
    let caption: String?
}

// MARK: - Message History Section (Isolated from High-Frequency Token Streaming)

struct LCAgentMessageHistorySection: View {
    let messages: [LCAgentMessage]
    @Binding var visibleWindowLimit: Int
    let isRunning: Bool
    let availableModelsForRegenerate: [LCAgentModelOption]
    let turnVariantInfo: (UUID) -> (activeIndex: Int, count: Int)?
    let turnFileChanges: (UUID) -> [LCAgentFileChangeSummary]
    let onOpenDump: ((String) -> Void)?
    let onPreviewImage: (UIImage, String?) -> Void
    let onEditMessage: (UUID, String) -> Void
    let onRegenerateTurn: (UUID?, String?) -> Void
    let onSelectTurnVariant: (UUID, Int) -> Void
    let onForkSession: (UUID) -> Void
    let onSelectMessageText: (String) -> Void
    let onOpenSessionChanges: () -> Void
    let onOpenFileDiff: (LCAgentFileChangeSummary) -> Void
    let onDeleteTurn: (UUID) -> Void

    var body: some View {
        let resultsByCallID = buildToolResultLookup()
        let pairedToolUseIDs = buildPairedToolUseIDs()
        let visibleMessages = filterVisibleMessages(pairedToolUseIDs: pairedToolUseIDs)
        let turnMetadata = buildTurnMetadata(visibleMessages: visibleMessages)
        let lastAssistantID = visibleMessages.last(where: { $0.role == .assistant })?.id
        let lastUserMessageID = messages.last(where: { $0.role == .user })?.id
        let hiddenEarlierCount = max(0, visibleMessages.count - visibleWindowLimit)
        let windowedMessages = hiddenEarlierCount > 0
            ? Array(visibleMessages.suffix(visibleWindowLimit))
            : visibleMessages

        if hiddenEarlierCount > 0 {
            Button {
                visibleWindowLimit += 60
            } label: {
                Label(
                    "Show \(hiddenEarlierCount) earlier \(hiddenEarlierCount == 1 ? "message" : "messages")",
                    systemImage: "arrow.up.circle"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 14)
                .frame(minHeight: 40)
                .background {
                    Capsule()
                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                }
                .overlay {
                    Capsule()
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                }
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }

        ForEach(windowedMessages) { message in
            let turnUserID = turnMetadata.turnUserIDByMessageID[message.id]
            let isFinalInTurn = turnMetadata.finalAssistantIDs.contains(message.id)
            let isStreamingThisMessage = isRunning
                && message.role == .assistant
                && isFinalInTurn
                && turnUserID != nil
                && turnUserID == lastUserMessageID
            let variantInfo = (message.role == .assistant && isFinalInTurn)
                ? turnUserID.flatMap { turnVariantInfo($0) }
                : nil
            let changesForTurn = (message.role == .assistant && isFinalInTurn)
                ? (turnUserID.map { turnFileChanges($0) } ?? [])
                : []

            LCAgentMessageRow(
                message: message,
                toolResultsByCallID: resultsByCallID,
                pairedToolUseIDs: pairedToolUseIDs,
                turnUserMessageID: turnUserID,
                isLatestAssistant: message.id == lastAssistantID,
                isStreamingThisMessage: isStreamingThisMessage,
                variantInfo: variantInfo,
                turnChanges: changesForTurn,
                availableModelsForRegenerate: availableModelsForRegenerate,
                isRunning: isRunning,
                onOpenDump: onOpenDump,
                onPreviewImage: onPreviewImage,
                onEditMessage: onEditMessage,
                onRegenerateTurn: onRegenerateTurn,
                onSelectTurnVariant: onSelectTurnVariant,
                onForkSession: onForkSession,
                onSelectMessageText: onSelectMessageText,
                onOpenSessionChanges: onOpenSessionChanges,
                onOpenFileDiff: onOpenFileDiff,
                onDeleteTurn: onDeleteTurn
            )

            if message.role == .user,
               !isRunning,
               !turnMetadata.turnsWithVisibleAssistant.contains(message.id),
               let emptyTurnVariant = turnVariantInfo(message.id),
               emptyTurnVariant.count > 1 {
                HStack(spacing: 8) {
                    LCAgentVersionPagerPill(
                        activeIndex: emptyTurnVariant.activeIndex,
                        count: emptyTurnVariant.count,
                        isDisabled: isRunning
                    ) { newIndex in
                        onSelectTurnVariant(message.id, newIndex)
                    }

                    Text("No reply on this attempt")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)

                    Spacer(minLength: 0)
                }
                .padding(.top, -2)
            }
        }
    }

    private struct TurnMetadata {
        let turnUserIDByMessageID: [UUID: UUID]
        let finalAssistantIDs: Set<UUID>
        let turnsWithVisibleAssistant: Set<UUID>
    }

    private func buildTurnMetadata(visibleMessages: [LCAgentMessage]) -> TurnMetadata {
        var turnUserIDByMessageID: [UUID: UUID] = [:]
        var currentTurnUserID: UUID?

        for message in messages {
            switch message.role {
            case .user:
                currentTurnUserID = message.id
                turnUserIDByMessageID[message.id] = message.id
            case .assistant, .tool:
                if let currentTurnUserID {
                    turnUserIDByMessageID[message.id] = currentTurnUserID
                }
            }
        }

        var lastVisibleAssistantByTurn: [UUID: UUID] = [:]
        for message in visibleMessages where message.role == .assistant {
            if let turnID = turnUserIDByMessageID[message.id] {
                lastVisibleAssistantByTurn[turnID] = message.id
            }
        }

        return TurnMetadata(
            turnUserIDByMessageID: turnUserIDByMessageID,
            finalAssistantIDs: Set(lastVisibleAssistantByTurn.values),
            turnsWithVisibleAssistant: Set(lastVisibleAssistantByTurn.keys)
        )
    }

    private func filterVisibleMessages(pairedToolUseIDs: Set<String>) -> [LCAgentMessage] {
        messages.filter { message in
            switch message.role {
            case .user:
                let hasText = !message.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let hasContexts = !(message.attachedContextLabels?.isEmpty ?? true)
                let hasImages = !message.imageBlocks.isEmpty
                return hasText || hasContexts || hasImages
            case .assistant:
                return message.blocks.contains { block in
                    switch block {
                    case .text(let text):
                        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    case .thinking(let thought):
                        return !thought.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    case .providerReasoning(let provider, let text, _, let opaqueData):
                        let hasText = !(text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                        return hasText || provider == "anthropic_redacted" || opaqueData != nil
                    case .toolUse, .image:
                        return true
                    case .toolResult:
                        return false
                    }
                }
            case .tool:
                // Eliminate phantom 12pt vertical gaps from .tool messages already paired into parent tool cards
                return message.blocks.contains { block in
                    if case .toolResult(let payload) = block {
                        return !pairedToolUseIDs.contains(payload.toolUseId)
                    }
                    return false
                }
            }
        }
    }

    private func buildToolResultLookup() -> [String: LCAgentToolResultPayload] {
        var lookup: [String: LCAgentToolResultPayload] = [:]
        for message in messages {
            for block in message.blocks {
                if case .toolResult(let payload) = block {
                    lookup[payload.toolUseId] = payload
                }
            }
        }
        return lookup
    }

    private func buildPairedToolUseIDs() -> Set<String> {
        var ids = Set<String>()
        for message in messages {
            for block in message.blocks {
                if case .toolUse(let call) = block {
                    ids.insert(call.id)
                }
            }
        }
        return ids
    }
}

// MARK: - Message Row

private struct LCAgentMessageRow: View {
    let message: LCAgentMessage
    let toolResultsByCallID: [String: LCAgentToolResultPayload]
    let pairedToolUseIDs: Set<String>
    let turnUserMessageID: UUID?
    let isLatestAssistant: Bool
    let isStreamingThisMessage: Bool
    let variantInfo: (activeIndex: Int, count: Int)?
    let turnChanges: [LCAgentFileChangeSummary]
    let availableModelsForRegenerate: [LCAgentModelOption]
    let isRunning: Bool
    let onOpenDump: ((String) -> Void)?
    let onPreviewImage: (UIImage, String?) -> Void
    let onEditMessage: (UUID, String) -> Void
    let onRegenerateTurn: (UUID?, String?) -> Void
    let onSelectTurnVariant: (UUID, Int) -> Void
    let onForkSession: (UUID) -> Void
    let onSelectMessageText: (String) -> Void
    let onOpenSessionChanges: () -> Void
    let onOpenFileDiff: (LCAgentFileChangeSummary) -> Void
    let onDeleteTurn: (UUID) -> Void

    var body: some View {
        VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 8) {
            switch message.role {
            case .user:
                LCAgentUserBubble(
                    displayText: message.displayText.trimmingCharacters(in: .whitespacesAndNewlines),
                    attachedContextLabels: message.attachedContextLabels ?? [],
                    imageBlocks: indexedImages(from: message.imageBlocks),
                    createdAt: message.createdAt,
                    wasEdited: message.wasEdited,
                    isRunning: isRunning,
                    onPreviewImage: onPreviewImage,
                    onEdit: {
                        onEditMessage(message.id, message.displayText)
                    },
                    onFork: {
                        onForkSession(message.id)
                    },
                    onDelete: {
                        onDeleteTurn(message.id)
                    }
                )
            case .assistant:
                LCAgentAssistantMessageBody(
                    message: message,
                    toolResultsByCallID: toolResultsByCallID,
                    turnUserMessageID: turnUserMessageID,
                    isLatestAssistant: isLatestAssistant,
                    isStreamingThisMessage: isStreamingThisMessage,
                    variantInfo: variantInfo,
                    turnChanges: turnChanges,
                    availableModelsForRegenerate: availableModelsForRegenerate,
                    isRunning: isRunning,
                    onOpenDump: onOpenDump,
                    onPreviewImage: onPreviewImage,
                    onRegenerateTurn: onRegenerateTurn,
                    onSelectTurnVariant: onSelectTurnVariant,
                    onForkSession: {
                        onForkSession(message.id)
                    },
                    onSelectMessageText: onSelectMessageText,
                    onOpenSessionChanges: onOpenSessionChanges,
                    onOpenFileDiff: onOpenFileDiff,
                    onDelete: {
                        onDeleteTurn(message.id)
                    }
                )
            case .tool:
                let unpairedResults: [LCAgentToolResultPayload] = message.blocks.compactMap { block in
                    if case .toolResult(let payload) = block, !pairedToolUseIDs.contains(payload.toolUseId) {
                        return payload
                    }
                    return nil
                }
                ForEach(unpairedResults) { payload in
                    LCAgentToolCallCard(
                        toolName: payload.name,
                        summary: payload.isError ? "Tool error" : "Tool result",
                        argumentsText: "",
                        outputText: payload.content,
                        isRunning: false,
                        isError: payload.isError,
                        durationSeconds: nil,
                        onOpenDump: onOpenDump
                    )
                    if let base64 = payload.imageBase64, !base64.isEmpty {
                        let caption = payload.name == "generate_image" ? "Generated Image" : "\(payload.name) output"
                        LCAgentCachedBase64ImageView(
                            base64: base64,
                            caption: caption,
                            contentMode: .fit,
                            maxHeight: 240,
                            cornerRadius: 14,
                            showsExpandBadge: true,
                            onTap: { uiImage in
                                onPreviewImage(uiImage, caption)
                            }
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
    }

    private func indexedImages(
        from raw: [(dataBase64: String, mimeType: String, caption: String?)]
    ) -> [LCAgentImageBlockItem] {
        raw.enumerated().map { index, item in
            LCAgentImageBlockItem(
                id: "\(index)-\(LCAgentImageCache.cacheKey(for: item.dataBase64))",
                dataBase64: item.dataBase64,
                mimeType: item.mimeType,
                caption: item.caption
            )
        }
    }
}

// MARK: - User Message Bubble

private struct LCAgentUserBubble: View {
    let displayText: String
    let attachedContextLabels: [String]
    let imageBlocks: [LCAgentImageBlockItem]
    let createdAt: Date
    let wasEdited: Bool
    let isRunning: Bool
    let onPreviewImage: (UIImage, String?) -> Void
    let onEdit: () -> Void
    let onFork: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 48)

            VStack(alignment: .trailing, spacing: 6) {
                if !attachedContextLabels.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(attachedContextLabels, id: \.self) { label in
                                LCAgentBadgePill(label, systemImage: "paperclip", tint: .accentColor)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                }

                if !imageBlocks.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(imageBlocks) { imageItem in
                                LCAgentCachedBase64ImageView(
                                    base64: imageItem.dataBase64,
                                    caption: imageItem.caption,
                                    contentMode: .fill,
                                    maxHeight: 140,
                                    cornerRadius: 14,
                                    onTap: { uiImage in
                                        onPreviewImage(uiImage, imageItem.caption)
                                    }
                                )
                                .frame(maxWidth: 200)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                }

                if !displayText.isEmpty {
                    Text(displayText)
                        .font(.body)
                        .foregroundStyle(Color.white)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background {
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .fill(Color.accentColor)
                        }
                }

                LCAgentUserActionFooter(
                    createdAt: createdAt,
                    wasEdited: wasEdited,
                    displayText: displayText,
                    isRunning: isRunning,
                    onEdit: onEdit,
                    onFork: onFork,
                    onDelete: onDelete
                )
            }
            .frame(maxWidth: 480, alignment: .trailing)
        }
        .contextMenu {
            if !displayText.isEmpty {
                Button("Copy", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = displayText
                }
                if !isRunning {
                    Button("Edit & Resend", systemImage: "pencil", action: onEdit)
                }
            }
            if !isRunning {
                Button("Fork from Here", systemImage: "arrow.triangle.branch", action: onFork)
                Button("Delete Turn", systemImage: "trash", role: .destructive, action: onDelete)
            }
        }
    }
}

// MARK: - Assistant Message Body

private struct LCAgentAssistantMessageBody: View {
    let message: LCAgentMessage
    let toolResultsByCallID: [String: LCAgentToolResultPayload]
    let turnUserMessageID: UUID?
    let isLatestAssistant: Bool
    let isStreamingThisMessage: Bool
    let variantInfo: (activeIndex: Int, count: Int)?
    let turnChanges: [LCAgentFileChangeSummary]
    let availableModelsForRegenerate: [LCAgentModelOption]
    let isRunning: Bool
    let onOpenDump: ((String) -> Void)?
    let onPreviewImage: (UIImage, String?) -> Void
    let onRegenerateTurn: (UUID?, String?) -> Void
    let onSelectTurnVariant: (UUID, Int) -> Void
    let onForkSession: () -> Void
    let onSelectMessageText: (String) -> Void
    let onOpenSessionChanges: () -> Void
    let onOpenFileDiff: (LCAgentFileChangeSummary) -> Void
    let onDelete: () -> Void

    @State private var copyTick = 0
    @State private var copied = false
    @State private var showDetailsPopover = false

    private var indexedBlocks: [LCAgentIndexedBlock] {
        message.blocks.enumerated().map { index, block in
            let stableID: String
            switch block {
            case .toolUse(let call):
                stableID = "tool-\(call.id)"
            case .toolResult(let payload):
                stableID = "result-\(payload.toolUseId)"
            case .thinking:
                stableID = "thinking-\(message.id.uuidString)-\(index)"
            case .providerReasoning(let provider, _, _, _):
                stableID = "provider-reasoning-\(provider)-\(message.id.uuidString)-\(index)"
            case .text:
                stableID = "text-\(message.id.uuidString)-\(index)"
            case .image(let dataBase64, _, _):
                stableID = "image-\(index)-\(LCAgentImageCache.cacheKey(for: dataBase64))"
            }
            return LCAgentIndexedBlock(id: stableID, block: block)
        }
    }

    private var copyableText: String {
        message.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(indexedBlocks) { item in
                switch item.block {
                case .thinking(let thought):
                    let trimmed = thought.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        LCAgentThinkingCard(thinkingText: trimmed, isStreaming: false)
                    }
                case .providerReasoning(let provider, let text, _, let opaqueData):
                    if let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                        LCAgentThinkingCard(thinkingText: trimmed, isStreaming: false)
                    } else if provider == "anthropic_redacted" || opaqueData != nil {
                        LCAgentEncryptedReasoningCapsule()
                    }
                case .text(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        LCAgentAssistantTextCard(text: trimmed)
                    }
                case .toolUse(let call):
                    let result = toolResultsByCallID[call.id]
                    let dumpId = LCAgentToolCallCard.extractedDumpId(from: call, result: result)
                    LCAgentToolCallCard(
                        toolName: call.name,
                        summary: toolCallSummary(call: call, result: result, extractedDumpId: dumpId),
                        argumentsText: call.inputJSON,
                        outputText: result?.content,
                        isRunning: result == nil,
                        isError: result?.isError ?? false,
                        durationSeconds: nil,
                        dumpId: dumpId,
                        onOpenDump: onOpenDump
                    )
                    if let base64 = result?.imageBase64, !base64.isEmpty {
                        let imageCaption = toolResultImageCaption(for: call)
                        LCAgentCachedBase64ImageView(
                            base64: base64,
                            caption: imageCaption,
                            contentMode: .fit,
                            maxHeight: 240,
                            cornerRadius: 14,
                            showsExpandBadge: true,
                            onTap: { uiImage in
                                onPreviewImage(uiImage, imageCaption)
                            }
                        )
                    }
                case .toolResult:
                    EmptyView()
                case .image(let dataBase64, _, let caption):
                    if !dataBase64.isEmpty {
                        LCAgentCachedBase64ImageView(
                            base64: dataBase64,
                            caption: caption,
                            contentMode: .fit,
                            maxHeight: 240,
                            cornerRadius: 14,
                            showsExpandBadge: true,
                            onTap: { uiImage in
                                onPreviewImage(uiImage, caption)
                            }
                        )
                    }
                }
            }

            if !turnChanges.isEmpty {
                LCAgentTurnChangesChip(
                    changes: turnChanges,
                    onOpenSessionChanges: onOpenSessionChanges,
                    onOpenFileDiff: onOpenFileDiff
                )
            }

            if !isStreamingThisMessage {
                LCAgentAssistantActionFooter(
                    message: message,
                    copyableText: copyableText,
                    variantInfo: variantInfo,
                    isLatestAssistant: isLatestAssistant,
                    isRunning: isRunning,
                    turnUserMessageID: turnUserMessageID,
                    availableModelsForRegenerate: availableModelsForRegenerate,
                    showDetailsPopover: $showDetailsPopover,
                    copyTick: $copyTick,
                    copied: $copied,
                    onSelectVariant: { newIndex in
                        if let turnUserMessageID {
                            onSelectTurnVariant(turnUserMessageID, newIndex)
                        }
                    },
                    onRegenerateTurn: onRegenerateTurn,
                    onSelectText: onSelectMessageText,
                    onForkSession: onForkSession,
                    onDelete: onDelete
                )
            }
        }
        .contextMenu {
            if !copyableText.isEmpty {
                Button("Copy Response", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = copyableText
                    copyTick += 1
                    copied = true
                }
                Button("Select Text", systemImage: "text.cursor") {
                    onSelectMessageText(copyableText)
                }
            }
            if isLatestAssistant && !isRunning {
                Button("Regenerate Response", systemImage: "arrow.clockwise") {
                    onRegenerateTurn(turnUserMessageID, nil)
                }
            }
            if !isRunning {
                Button("Fork Session from Here", systemImage: "arrow.triangle.branch", action: onForkSession)
            }
            Button("Turn Details", systemImage: "info.circle") {
                showDetailsPopover = true
            }
            if !isRunning {
                Button("Delete Turn", systemImage: "trash", role: .destructive, action: onDelete)
            }
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            copied = false
        }
    }

    private func toolResultImageCaption(for call: LCAgentToolCall) -> String {
        if call.name == "generate_image" {
            if let prompt = call.decodedArguments()?["prompt"]?.stringValue,
               let cleaned = LCAgentDisplayHelpers.nonEmpty(prompt) {
                return cleaned
            }
            return "Generated Image"
        }
        if call.name.localizedCaseInsensitiveContains("screenshot") {
            return "\(call.name) screenshot"
        }
        return "\(call.name) output"
    }

    private func toolCallSummary(
        call: LCAgentToolCall,
        result: LCAgentToolResultPayload?,
        extractedDumpId: String? = nil
    ) -> String {
        if let args = call.decodedArguments() {
            if let path = args["path"]?.stringValue ?? args["file_path"]?.stringValue {
                return path
            }
            if let query = args["query"]?.stringValue ?? args["pattern"]?.stringValue {
                return query
            }
            if let dumpId = args["dump_id"]?.stringValue ?? args["dumpId"]?.stringValue {
                return dumpId
            }
            if let extractedDumpId {
                return extractedDumpId
            }
            if let appLabel = args["name"]?.stringValue ?? args["bundle_id"]?.stringValue,
               !appLabel.isEmpty {
                return appLabel
            }
        }
        if let extractedDumpId {
            return extractedDumpId
        }
        if let result {
            return result.isError ? "Failed" : "Completed"
        }
        return "Running…"
    }
}

struct LCAgentAssistantTextCard: View {
    let text: String

    var body: some View {
        LCAgentMarkdownView(text: text)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
            }
    }
}
