//
//  LCAgentChatView+ActionsAndImageProcessor.swift
//  LiveContainerSwiftUI
//
//  Composer actions, slash/mention command orchestration, multimodal attachment
//  handling, and off-main image downscaling/JPEG encoding for LCAgentChatView.
//

import ImageIO
import PhotosUI
import SwiftUI
import UIKit

extension LCAgentChatView {
    // MARK: - Composer & Multimodal Actions

    func toggleVoiceInput() {
        if !(voiceController.activeOwnerID == Self.chatVoiceOwnerID && voiceController.isActive) {
            voiceBaseDraft = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        voiceController.clearError()
        voiceController.toggle(ownerID: Self.chatVoiceOwnerID) { spoken in
            let cleaned = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            composerText = voiceBaseDraft.isEmpty ? cleaned : "\(voiceBaseDraft) \(cleaned)"
        }
    }

    // MARK: - Slash Command & Mention Engine Helpers

    func refreshSlashAndMentionSuggestions() {
        let input = composerText
        let trimmedLeading = input.drop(while: { $0 == " " || $0 == "\t" })
        if trimmedLeading.hasPrefix("/") && !input.contains("\n") && !input.contains("\r") {
            let detectedSlash = LCAgentSlashMentionEngine.detectSlashSuggestions(
                input: input,
                projectRoot: activeProjectRoot
            )
            slashSuggestions = detectedSlash
            if !detectedSlash.isEmpty {
                mentionSuggestions = []
                return
            }
        } else {
            slashSuggestions = []
        }

        if input.contains("@") {
            let activeProject = manager.projects.first { $0.id == manager.activeProjectId }
            if let match = LCAgentSlashMentionEngine.detectMentionSuggestions(
                input: input,
                activeProject: activeProject,
                dumps: dumpStore.entries
            ), !match.suggestions.isEmpty {
                mentionSuggestions = match.suggestions
            } else {
                mentionSuggestions = []
            }
        } else {
            mentionSuggestions = []
        }
    }

    func handleMentionSelection(_ mention: LCAgentContextMention) {
        let activeProject = manager.projects.first { $0.id == manager.activeProjectId }
        if let match = LCAgentSlashMentionEngine.detectMentionSuggestions(
            input: composerText,
            activeProject: activeProject,
            dumps: dumpStore.entries
        ) {
            var updated = composerText
            updated.replaceSubrange(match.tokenRange, with: "")
            while updated.hasSuffix("  ") {
                updated.removeLast()
            }
            composerText = updated
        }

        if !attachedMentions.contains(where: { $0.id == mention.id }) {
            attachedMentions.append(mention)
        }
        mentionSuggestions = []
        dismissedPaletteInput = nil
        isComposerFocused = true
    }

    func handleSlashSuggestionSelection(_ suggestion: LCAgentSlashSuggestion) {
        slashSuggestions = []
        mentionSuggestions = []
        dismissedPaletteInput = nil

        switch suggestion.kind {
        case .skill(let skill):
            activeInvokedSkill = skill
            composerText = ""
            isComposerFocused = true
        case .builtin(.search):
            composerText = "/search "
            isComposerFocused = true
        case .builtin(let command):
            composerText = ""
            executeBuiltinSlashCommand(command, arguments: "")
        }
    }

    private func executeBuiltinSlashCommand(
        _ command: LCAgentBuiltinSlashCommand,
        arguments: String
    ) {
        let trimmedArg = arguments.trimmingCharacters(in: .whitespacesAndNewlines)

        switch command {
        case .compact:
            Task { await runCompactCommand() }

        case .newChat:
            manager.createNewSession(projectId: manager.activeProjectId)
            attachments.removeAll()
            imageAttachments.removeAll()
            attachedMentions.removeAll()
            activeInvokedSkill = nil
            composerNotice = manager.isIncognito
                ? "Started a fresh incognito chat."
                : "Started a new chat session."

        case .incognito:
            manager.toggleIncognitoMode()
            composerNotice = manager.isIncognito
                ? "Incognito Mode enabled — chat disappears on exit."
                : "Exited Incognito Mode."

        case .memory:
            skillsMemorySheetTab = .memory

        case .skills:
            skillsMemorySheetTab = .skills

        case .model:
            showModelSwitcherSheet = true

        case .sessions:
            showSessionsSheet = true

        case .context:
            showContextPopover = true

        case .mcp:
            Task { await runMCPCommand() }

        case .effort:
            if trimmedArg.isEmpty {
                let cycleOrder: [LCAgentReasoningEffort] = [.auto, .low, .medium, .high, .xhigh, .max, .off]
                let current = manager.config.enableThinking ? manager.config.reasoningEffort : .off
                let nextIndex = ((cycleOrder.firstIndex(of: current) ?? 0) + 1) % cycleOrder.count
                let nextEffort = cycleOrder[nextIndex]
                var updated = manager.config
                updated.reasoningEffort = nextEffort
                updated.enableThinking = !nextEffort.isDisabled
                manager.saveConfig(updated, refreshCatalogIfChanged: false)
                composerNotice = "Reasoning effort set to \(nextEffort.displayName)."
            } else if let parsed = parseReasoningEffortArgument(trimmedArg) {
                var updated = manager.config
                updated.reasoningEffort = parsed
                updated.enableThinking = !parsed.isDisabled
                manager.saveConfig(updated, refreshCatalogIfChanged: false)
                composerNotice = "Reasoning effort set to \(parsed.displayName)."
            } else {
                composerNotice = "Unknown effort '\(trimmedArg)'. Use: auto, off, minimal, low, medium, high, xhigh, or max."
            }

        case .search:
            guard !trimmedArg.isEmpty else {
                composerText = "/search "
                isComposerFocused = true
                composerNotice = "Enter a query after /search (e.g. /search Swift 6 concurrency)."
                return
            }
            let payloads = attachments.map(\.contextPayload)
            let pendingImages = imageAttachments
            let pendingMentions = attachedMentions
            let pendingSkillName = activeInvokedSkill?.name
            attachments.removeAll()
            imageAttachments.removeAll()
            attachedMentions.removeAll()
            activeInvokedSkill = nil
            isComposerFocused = false
            manager.sendUserMessage(
                "Use live web_search to research and answer with current sources: \(trimmedArg)",
                contextAttachments: payloads,
                imageAttachments: pendingImages,
                attachedMentions: pendingMentions,
                invokedSkillName: pendingSkillName
            )

        case .planMode, .buildMode, .autoMode:
            let mode: LCAgentMode = command == .planMode ? .plan : (command == .autoMode ? .auto : .build)
            setAgentMode(mode)

        case .permissions:
            let config = manager.config
            let budget = config.maxTurns == 0 ? "unlimited" : "\(config.maxTurns)"
            composerNotice = "Mode: \(config.agentMode.displayName) • Step budget: \(budget) • Local network inspection: \(config.allowLocalNetworkInspection ? "on" : "off")"

        case .resume:
            if manager.currentThread.wasInterrupted || manager.currentThread.lastError != nil {
                manager.resumeInterruptedRun()
                composerNotice = "Resuming the previous run…"
            } else {
                composerNotice = "No interrupted run to resume."
            }

        case .help:
            composerNotice = "Commands: /compact, /new, /incognito, /skills, /memory, /model, /effort, /search, /context, /mcp, /sessions, /plan, /build, /auto, /permissions, /resume • Type @ to attach project files, apps, dumps, @memory, or @linux."
        }
    }

    func setAgentMode(_ mode: LCAgentMode) {
        guard manager.config.agentMode != mode else {
            composerNotice = "Already in \(mode.displayName) mode."
            return
        }
        var updated = manager.config
        updated.agentMode = mode
        manager.saveConfig(updated, refreshCatalogIfChanged: false)
        composerNotice = "\(mode.displayName) mode: \(mode.subtitle)"
    }

    private func parseReasoningEffortArgument(_ raw: String) -> LCAgentReasoningEffort? {
        switch raw.lowercased() {
        case "auto": return .auto
        case "off", "none", "disabled", "false", "0": return .off
        case "minimal", "min": return .minimal
        case "low": return .low
        case "medium", "med": return .medium
        case "high": return .high
        case "xhigh", "x-high", "x_high", "extra_high", "extrahigh": return .xhigh
        case "max": return .max
        default: return nil
        }
    }

    func runCompactCommand() async {
        composerNotice = "Compacting conversation context…"
        let summary = await manager.compactCurrentSessionNow()
        composerNotice = summary
    }

    private func runMCPCommand() async {
        let mcpManager = LCMCPClientManager.shared
        let enabledServers = mcpManager.servers.filter(\.isEnabled)
        guard !enabledServers.isEmpty else {
            composerNotice = "No enabled MCP servers configured. Opening Settings…"
            showSettingsSheet = true
            return
        }
        composerNotice = "Reconnecting \(enabledServers.count) enabled MCP server\(enabledServers.count == 1 ? "" : "s")…"
        await mcpManager.refreshAllEnabled(forceReconnect: true)
        let toolCount = enabledServers.reduce(0) { partial, server in
            partial + (mcpManager.discoveredToolsByServer[server.id]?.count ?? 0)
        }
        composerNotice = "MCP refreshed: \(enabledServers.count) server\(enabledServers.count == 1 ? "" : "s") synced (\(toolCount) tool\(toolCount == 1 ? "" : "s"))."
    }

    func sendOrSteerPrompt() {
        voiceController.cancel(ownerID: Self.chatVoiceOwnerID)
        let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !imageAttachments.isEmpty || activeInvokedSkill != nil else { return }

        if let parsedSlash = LCAgentSlashMentionEngine.parseSubmittedSlashCommand(
            trimmed,
            projectRoot: activeProjectRoot
        ) {
            switch parsedSlash.command {
            case .builtin(let command):
                composerText = ""
                voiceBaseDraft = ""
                slashSuggestions = []
                mentionSuggestions = []
                dismissedPaletteInput = nil
                executeBuiltinSlashCommand(command, arguments: parsedSlash.arguments)
                return

            case .skill(let skill):
                let payloads = attachments.map(\.contextPayload)
                let pendingImages = imageAttachments
                let pendingMentions = attachedMentions
                composerText = ""
                voiceBaseDraft = ""
                attachments.removeAll()
                imageAttachments.removeAll()
                attachedMentions.removeAll()
                activeInvokedSkill = nil
                slashSuggestions = []
                mentionSuggestions = []
                dismissedPaletteInput = nil
                isComposerFocused = false

                let promptText = parsedSlash.arguments.isEmpty ? "Run /\(skill.name)" : parsedSlash.arguments
                manager.sendUserMessage(
                    promptText,
                    contextAttachments: payloads,
                    imageAttachments: pendingImages,
                    attachedMentions: pendingMentions,
                    invokedSkillName: skill.name
                )
                return
            }
        }

        let payloads = attachments.map(\.contextPayload)
        let pendingImages = imageAttachments
        let pendingMentions = attachedMentions
        let pendingSkillName = activeInvokedSkill?.name
        composerText = ""
        voiceBaseDraft = ""
        attachments.removeAll()
        imageAttachments.removeAll()
        attachedMentions.removeAll()
        activeInvokedSkill = nil
        slashSuggestions = []
        mentionSuggestions = []
        dismissedPaletteInput = nil
        isComposerFocused = false

        let effectivePrompt: String
        if !trimmed.isEmpty {
            effectivePrompt = trimmed
        } else if let pendingSkillName {
            effectivePrompt = "Run /\(pendingSkillName)"
        } else {
            effectivePrompt = ""
        }

        manager.sendUserMessage(
            effectivePrompt,
            contextAttachments: payloads,
            imageAttachments: pendingImages,
            attachedMentions: pendingMentions,
            invokedSkillName: pendingSkillName
        )
    }

    func captureDebugAppScreenshot() async {
        guard imageAttachments.count < Self.maxImageAttachments else {
            composerNotice = "You can attach up to \(Self.maxImageAttachments) images per message."
            return
        }
        guard let debugManager = DataManager.shared.model.activeDebugManager ?? sharedModel.activeDebugManager else {
            composerNotice = "No active Debug Studio app is running. Launch an app in Debug Mode to capture a screenshot."
            return
        }

        isCapturingScreenshot = true
        defer { isCapturingScreenshot = false }

        do {
            let result = try await debugManager.captureScreenshot(includeTree: false, maxWidth: 1080)
            guard !result.pngBase64.isEmpty,
                  let rawData = Data(base64Encoded: result.pngBase64, options: .ignoreUnknownCharacters) else {
                composerNotice = "Debug app returned an empty screenshot."
                return
            }
            guard let jpegBase64 = await LCAgentImageProcessor.encodeDownscaledJPEG(
                from: rawData,
                maxDimension: 1280,
                quality: 0.78
            ) else {
                composerNotice = "Could not compress captured debug screenshot."
                return
            }
            guard imageAttachments.count < Self.maxImageAttachments else {
                composerNotice = "You can attach up to \(Self.maxImageAttachments) images per message."
                return
            }
            let appLabel = sharedModel.activeDebugApp?.displayName ?? "Debug App"
            imageAttachments.append(
                LCAgentImageAttachment(
                    dataBase64: jpegBase64,
                    mimeType: "image/jpeg",
                    caption: "\(appLabel) (\(result.width)×\(result.height))"
                )
            )
        } catch {
            composerNotice = "Screenshot failed: \(error.localizedDescription)"
        }
    }

    func loadPickedPhotos(_ items: [PhotosPickerItem]) async {
        var failedCount = 0
        var lastErrorDescription: String?
        var skippedForLimit = false

        for item in items {
            if imageAttachments.count >= Self.maxImageAttachments {
                skippedForLimit = true
                break
            }
            do {
                guard let rawData = try await item.loadTransferable(type: Data.self),
                      let base64 = await LCAgentImageProcessor.encodeDownscaledJPEG(from: rawData) else {
                    failedCount += 1
                    continue
                }
                if imageAttachments.count >= Self.maxImageAttachments {
                    skippedForLimit = true
                    break
                }
                imageAttachments.append(
                    LCAgentImageAttachment(
                        dataBase64: base64,
                        mimeType: "image/jpeg",
                        caption: nil
                    )
                )
            } catch {
                failedCount += 1
                lastErrorDescription = error.localizedDescription
            }
        }

        if failedCount > 0 {
            if failedCount == 1, let lastErrorDescription {
                composerNotice = "Could not load selected photo: \(lastErrorDescription)"
            } else if failedCount == 1 {
                composerNotice = "Could not load or decode the selected photo."
            } else {
                composerNotice = "Could not load \(failedCount) selected photos."
            }
        } else if skippedForLimit {
            composerNotice = "You can attach up to \(Self.maxImageAttachments) images per message."
        }
    }

    func pasteClipboardImage() async {
        guard imageAttachments.count < Self.maxImageAttachments else {
            composerNotice = "You can attach up to \(Self.maxImageAttachments) images per message."
            return
        }
        guard let image = UIPasteboard.general.image else {
            composerNotice = "No image found on the clipboard."
            return
        }
        if let base64 = await LCAgentImageProcessor.encodeDownscaledJPEG(from: image) {
            guard imageAttachments.count < Self.maxImageAttachments else {
                composerNotice = "You can attach up to \(Self.maxImageAttachments) images per message."
                return
            }
            imageAttachments.append(
                LCAgentImageAttachment(
                    dataBase64: base64,
                    mimeType: "image/jpeg",
                    caption: "Pasted Image"
                )
            )
        } else {
            composerNotice = "Could not encode pasted clipboard image."
        }
    }

    func toggleDebugAppAttachment() {
        let id = "context.debug.active"
        if let existingIndex = attachments.firstIndex(where: { $0.id == id }) {
            attachments.remove(at: existingIndex)
            return
        }
        guard let debugManager = DataManager.shared.model.activeDebugManager ?? sharedModel.activeDebugManager else { return }
        let appName = sharedModel.activeDebugApp?.displayName ?? "Running Guest App"
        let bundleId = sharedModel.activeDebugApp?.bundleIdentifier ?? ""
        let pid = debugManager.telemetryStore.pid
        let payload = "Active Debug Studio App: \(appName) (bundleId=\(bundleId), pid=\(pid), connected=\(debugManager.isConnected)). Use debug_* tools to inspect its live logs, network traffic, view hierarchy, or runtime."
        attachments.append(
            LCAgentComposerAttachment(
                id: id,
                label: appName,
                systemImage: "ladybug.fill",
                contextPayload: payload
            )
        )
    }

    func toggleActiveProjectAttachment() {
        guard let project = manager.projects.first(where: { $0.id == manager.activeProjectId }) else { return }
        let id = "context.project.\(project.id)"
        if let existingIndex = attachments.firstIndex(where: { $0.id == id }) {
            attachments.remove(at: existingIndex)
            return
        }
        let payload = "Active Studio Project: \(project.name) (id=\(project.id), bundleId=\(project.bundleIdentifier), sdk=\(project.sdkVersion))."
        attachments.append(
            LCAgentComposerAttachment(
                id: id,
                label: project.name,
                systemImage: "folder.fill",
                contextPayload: payload
            )
        )
    }

    func addDumpAttachment(_ entry: LCDumpIndexEntry) {
        let id = "context.dump.\(entry.dumpId)"
        guard !attachments.contains(where: { $0.id == id }) else { return }
        let bundleId = entry.bundleIdentifier.isEmpty ? "unknown" : entry.bundleIdentifier
        let payload = "Attached Binary Dump: \(entry.displayName) (dumpId=\(entry.dumpId), bundleId=\(bundleId), targets=\(entry.targetCount), objcClasses=\(entry.totalObjCClasses), swiftTypes=\(entry.totalSwiftTypes)). Use dump_* tools to query symbols, headers, and strings."
        attachments.append(
            LCAgentComposerAttachment(
                id: id,
                label: entry.displayName,
                systemImage: "cpu.fill",
                contextPayload: payload
            )
        )
    }

    func removeAttachment(_ id: String) {
        attachments.removeAll { $0.id == id }
    }

    func removeImageAttachment(_ id: UUID) {
        imageAttachments.removeAll { $0.id == id }
    }

    func consumeInitialPromptIfNeeded() {
        guard let prompt = sharedModel.studioInitialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !prompt.isEmpty else {
            return
        }
        sharedModel.studioInitialPrompt = nil

        if manager.hasConfiguredCredentials && !manager.isRunning {
            manager.sendPrompt(prompt, contextAttachments: [], imageAttachments: [])
        } else {
            composerText = prompt
            isComposerFocused = true
        }
    }

    func consumePendingOverlayDraftIfNeeded() {
        guard let draft = overlayManager.pendingComposerDraft?.trimmingCharacters(in: .whitespacesAndNewlines),
              !draft.isEmpty else {
            return
        }
        overlayManager.pendingComposerDraft = nil
        let existing = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        composerText = existing.isEmpty ? draft : "\(existing) \(draft)"
    }
}

// MARK: - Off-Main Image Downscaler & JPEG Encoder

private enum LCAgentImageProcessor {
    static func encodeDownscaledJPEG(
        from rawData: Data,
        maxDimension: CGFloat = 1280,
        quality: CGFloat = 0.8
    ) async -> String? {
        await Task.detached(priority: .userInitiated) {
            downscaleAndEncode(data: rawData, maxDimension: maxDimension, quality: quality)
        }.value
    }

    static func encodeDownscaledJPEG(
        from image: UIImage,
        maxDimension: CGFloat = 1280,
        quality: CGFloat = 0.8
    ) async -> String? {
        await Task.detached(priority: .userInitiated) {
            downscaleAndEncode(image, maxDimension: maxDimension, quality: quality)
        }.value
    }

    private nonisolated static func downscaleAndEncode(
        data rawData: Data,
        maxDimension: CGFloat,
        quality: CGFloat
    ) -> String? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(rawData as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let maxPixels = max(1, Int(maxDimension.rounded()))
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            return nil
        }
        let thumbnailImage = UIImage(cgImage: cgImage)
        guard let jpegData = thumbnailImage.jpegData(compressionQuality: quality) else {
            return nil
        }
        return jpegData.base64EncodedString()
    }

    private nonisolated static func downscaleAndEncode(
        _ image: UIImage,
        maxDimension: CGFloat,
        quality: CGFloat
    ) -> String? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let longest = max(size.width, size.height)
        let targetImage: UIImage
        if longest > maxDimension {
            let scale = maxDimension / longest
            let targetSize = CGSize(
                width: max(1, (size.width * scale).rounded()),
                height: max(1, (size.height * scale).rounded())
            )
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1.0
            let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
            targetImage = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
        } else {
            targetImage = image
        }
        guard let jpegData = targetImage.jpegData(compressionQuality: quality) else {
            return nil
        }
        return jpegData.base64EncodedString()
    }
}
