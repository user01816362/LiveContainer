//
//  LCAgentSlashMentionEngine.swift
//  LiveContainerSwiftUI
//
//  Swift 6 autocomplete and on-demand context resolution engine for:
//  - `/` Slash Commands (built-in commands + discovered SKILL.md workflows)
//  - `@` Mentions (project files, folders, installed LiveContainer apps,
//    saved Binary Inspector dumps, @memory, and @linux)
//  Only explicitly attached mentions are resolved at send time into a bounded
//  `<attached_mentions>...</attached_mentions>` block (24 KB/file, 64 KB total).
//

import Foundation

// MARK: - Slash Command Models

enum LCAgentBuiltinSlashCommand: String, CaseIterable, Identifiable, Hashable, Sendable {
    case compact
    case newChat
    case incognito
    case memory
    case skills
    case search
    case effort
    case model
    case context
    case mcp
    case sessions
    case planMode = "plan"
    case buildMode = "build"
    case autoMode = "auto"
    case permissions
    case resume
    case help

    var id: String { rawValue }

    var trigger: String {
        switch self {
        case .compact: return "/compact"
        case .newChat: return "/new"
        case .incognito: return "/incognito"
        case .memory: return "/memory"
        case .skills: return "/skills"
        case .search: return "/search"
        case .effort: return "/effort"
        case .model: return "/model"
        case .context: return "/context"
        case .mcp: return "/mcp"
        case .sessions: return "/sessions"
        case .planMode: return "/plan"
        case .buildMode: return "/build"
        case .autoMode: return "/auto"
        case .permissions: return "/permissions"
        case .resume: return "/resume"
        case .help: return "/help"
        }
    }

    var aliases: [String] {
        switch self {
        case .compact: return ["compress", "summarize"]
        case .newChat: return ["newchat", "new-chat", "clear", "reset"]
        case .incognito: return ["private", "ephemeral"]
        case .memory: return ["memories", "remember"]
        case .skills: return ["skill"]
        case .search: return ["web", "find"]
        case .effort: return ["thinking", "reasoning"]
        case .model: return ["provider"]
        case .context: return ["tokens", "usage"]
        case .mcp: return ["tools", "servers"]
        case .sessions: return ["history", "chats"]
        case .planMode: return ["plan-mode", "readonly"]
        case .buildMode: return ["build-mode"]
        case .autoMode: return ["auto-mode"]
        case .permissions: return ["mode", "approval"]
        case .resume: return ["continue"]
        case .help: return ["commands", "?"]
        }
    }

    var title: String {
        switch self {
        case .compact: return "Compact Context"
        case .newChat: return "New Chat"
        case .incognito: return "Incognito Mode"
        case .memory: return "Agent Memory"
        case .skills: return "Skills"
        case .search: return "Web Search"
        case .effort: return "Reasoning Effort"
        case .model: return "Switch Model"
        case .context: return "Context Usage"
        case .mcp: return "MCP Servers"
        case .sessions: return "Past Sessions"
        case .planMode: return "Plan Mode (Read-Only)"
        case .buildMode: return "Build Mode"
        case .autoMode: return "Auto Mode"
        case .permissions: return "Current Permissions"
        case .resume: return "Resume Interrupted Run"
        case .help: return "Slash Commands Help"
        }
    }

    var subtitle: String {
        switch self {
        case .compact: return "Summarize older turns to free context window"
        case .newChat: return "Start a fresh conversation thread"
        case .incognito: return "Toggle ephemeral chat without saving history or memory"
        case .memory: return "Inspect or manage persistent MEMORY.md notes"
        case .skills: return "Browse or manage agentskills.io SKILL.md workflows"
        case .search: return "Configure or run Live Web Search"
        case .effort: return "Adjust reasoning effort (low, medium, high, max)"
        case .model: return "Pick active AI provider and model"
        case .context: return "Inspect token usage, cache hits, and context window"
        case .mcp: return "Inspect connected MCP tool servers"
        case .sessions: return "Browse or search previous saved chat sessions"
        case .planMode: return "Read-only exploration and planning (mutating tools disabled)"
        case .buildMode: return "Full tools with confirmation on destructive actions"
        case .autoMode: return "Run allowed tools autonomously; explicit confirm gates remain"
        case .permissions: return "Show active mode, step budget, and local network privacy gate"
        case .resume: return "Resume an interrupted run or step-limit pause"
        case .help: return "Show available /commands and @mentions"
        }
    }

    var iconName: String {
        switch self {
        case .compact: return "arrow.down.right.and.arrow.up.left"
        case .newChat: return "square.and.pencil"
        case .incognito: return "eye.slash"
        case .memory: return "brain"
        case .skills: return "wand.and.stars"
        case .search: return "globe"
        case .effort: return "dial.medium"
        case .model: return "cpu"
        case .context: return "gauge.with.dots.needle.67percent"
        case .mcp: return "puzzlepiece.extension"
        case .sessions: return "clock.arrow.circlepath"
        case .planMode: return "map"
        case .buildMode: return "hammer"
        case .autoMode: return "bolt"
        case .permissions: return "shield.checkered"
        case .resume: return "play.circle"
        case .help: return "questionmark.circle"
        }
    }
}

enum LCAgentSlashCommandKind: Hashable, Sendable {
    case builtin(LCAgentBuiltinSlashCommand)
    case skill(LCAgentSkillMetadata)
}

struct LCAgentSlashSuggestion: Identifiable, Hashable, Sendable {
    let id: String
    let trigger: String
    let title: String
    let subtitle: String
    let iconName: String
    let badge: String
    let kind: LCAgentSlashCommandKind

    init(
        id: String,
        trigger: String,
        title: String,
        subtitle: String,
        iconName: String,
        badge: String,
        kind: LCAgentSlashCommandKind
    ) {
        self.id = id
        self.trigger = trigger
        self.title = title
        self.subtitle = subtitle
        self.iconName = iconName
        self.badge = badge
        self.kind = kind
    }
}

// MARK: - Context Mention Models

enum LCAgentContextMentionKind: String, Codable, Hashable, Sendable {
    case file
    case folder
    case app
    case dump
    case memory
    case linux

    var badgeTitle: String {
        switch self {
        case .file: return "File"
        case .folder: return "Folder"
        case .app: return "App"
        case .dump: return "Dump"
        case .memory: return "Memory"
        case .linux: return "Linux"
        }
    }
}

struct LCAgentContextMention: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let kind: LCAgentContextMentionKind
    let label: String
    let subtitle: String
    let referenceValue: String
    let iconName: String

    init(
        id: String? = nil,
        kind: LCAgentContextMentionKind,
        label: String,
        subtitle: String,
        referenceValue: String,
        iconName: String
    ) {
        self.id = id ?? "\(kind.rawValue):\(referenceValue)"
        self.kind = kind
        self.label = label
        self.subtitle = subtitle
        self.referenceValue = referenceValue
        self.iconName = iconName
    }

    var chipTitle: String {
        "@\(label)"
    }
}

// MARK: - Slash & Mention Engine

@MainActor
enum LCAgentSlashMentionEngine {
    nonisolated static let maxMentionSuggestions = 16
    nonisolated static let maxFileBytes = 24 * 1024
    nonisolated static let maxTotalMentionsBytes = 64 * 1024
    nonisolated static let maxFolderEntries = 80

    // MARK: - Slash Autocomplete

    /// Activates when trimmed input begins with `/` and has no newline yet (and no trailing
    /// arguments whitespace after the command token). Filters built-in commands + discovered
    /// `SKILL.md` skills by prefix or substring.
    static func detectSlashSuggestions(
        input: String,
        projectRoot: URL?
    ) -> [LCAgentSlashSuggestion] {
        guard !input.contains("\n"), !input.contains("\r") else {
            return []
        }

        let trimmedLeading = String(input.drop(while: { $0 == " " || $0 == "\t" }))
        guard trimmedLeading.hasPrefix("/") else {
            return []
        }

        // Once the user types a space after the slash token (entering arguments), dismiss popup.
        guard !trimmedLeading.contains(where: { $0.isWhitespace }) else {
            return []
        }

        let query = String(trimmedLeading.dropFirst()).lowercased()
        let skills = LCAgentSkillManager.shared.discoverSkills(projectRoot: projectRoot)

        var ranked: [(score: Int, suggestion: LCAgentSlashSuggestion)] = []

        for command in LCAgentBuiltinSlashCommand.allCases {
            let suggestion = makeBuiltinSuggestion(command)
            if let score = scoreBuiltinCommand(command, query: query) {
                ranked.append((score: score, suggestion: suggestion))
            }
        }

        for skill in skills {
            let suggestion = makeSkillSuggestion(skill)
            if let score = scoreSkill(skill, query: query) {
                ranked.append((score: score, suggestion: suggestion))
            }
        }

        ranked.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score < rhs.score
            }
            return lhs.suggestion.trigger.localizedStandardCompare(rhs.suggestion.trigger) == .orderedAscending
        }

        return ranked.map(\.suggestion)
    }

    /// Parses a submitted single-line slash command such as `/compact`, `/effort high`,
    /// or `/pdf-processing extract tables` into its command kind and remaining arguments.
    static func parseSubmittedSlashCommand(
        _ input: String,
        projectRoot: URL?
    ) -> (command: LCAgentSlashCommandKind, arguments: String)? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }

        let withoutSlash = String(trimmed.dropFirst())
        let tokenEnd = withoutSlash.firstIndex(where: { $0.isWhitespace }) ?? withoutSlash.endIndex
        let token = String(withoutSlash[..<tokenEnd]).lowercased()
        guard !token.isEmpty else { return nil }

        let remainder = tokenEnd < withoutSlash.endIndex
            ? String(withoutSlash[tokenEnd...]).trimmingCharacters(in: .whitespacesAndNewlines)
            : ""

        for builtin in LCAgentBuiltinSlashCommand.allCases {
            let canonical = String(builtin.trigger.dropFirst()).lowercased()
            if token == canonical || token == builtin.rawValue.lowercased() || builtin.aliases.contains(token) {
                return (.builtin(builtin), remainder)
            }
        }

        let skills = LCAgentSkillManager.shared.discoverSkills(projectRoot: projectRoot)
        if let matchedSkill = skills.first(where: { $0.name.lowercased() == token }) {
            return (.skill(matchedSkill), remainder)
        }

        return nil
    }

    // MARK: - Mention Autocomplete

    /// Activates when the trailing token starts with `@` (preceded by start-of-string or
    /// whitespace), returning up to 16 ranked suggestions across active project files/folders,
    /// installed LiveContainer apps, saved dumps, `@memory`, and `@linux`.
    static func detectMentionSuggestions(
        input: String,
        activeProject: LCStudioProjectInfo?,
        dumps: [LCDumpIndexEntry]?
    ) -> (tokenRange: Range<String.Index>, suggestions: [LCAgentContextMention])? {
        guard !input.isEmpty else { return nil }
        guard let lastChar = input.last, !lastChar.isWhitespace else { return nil }

        var tokenStart = input.endIndex
        while tokenStart > input.startIndex {
            let prev = input.index(before: tokenStart)
            if input[prev].isWhitespace {
                break
            }
            tokenStart = prev
        }

        let token = input[tokenStart..<input.endIndex]
        guard token.hasPrefix("@") else { return nil }

        // Require `@` to be at start-of-string or immediately after whitespace (ignores emails).
        if tokenStart > input.startIndex {
            let beforeAt = input[input.index(before: tokenStart)]
            guard beforeAt.isWhitespace else { return nil }
        }

        let query = String(token.dropFirst()).lowercased()
        let tokenRange = tokenStart..<input.endIndex

        var candidates: [(priorityBias: Int, mention: LCAgentContextMention)] = []

        // 1. Special built-in mentions (@memory, @linux)
        LCAgentMemoryManager.shared.ensureLoaded()
        let memoryCount = LCAgentMemoryManager.shared.entries.count
        candidates.append((
            priorityBias: 0,
            mention: LCAgentContextMention(
                id: "memory:default",
                kind: .memory,
                label: "memory",
                subtitle: memoryCount > 0
                    ? "Attach Agent MEMORY.md (\(memoryCount) saved entries)"
                    : "Attach Agent MEMORY.md & persistent notes",
                referenceValue: "memory",
                iconName: "brain"
            )
        ))

        let linuxManager = LCLinuxWorkspaceManager.shared
        let linuxSubtitle: String
        if let container = linuxManager.activeContainer {
            linuxSubtitle = "\(container.name) (\(container.distro.displayName)) • \(linuxManager.runtimeState.statusText)"
        } else {
            linuxSubtitle = "Linux OS workspace status & host mounts"
        }
        candidates.append((
            priorityBias: 1,
            mention: LCAgentContextMention(
                id: "linux:workspace",
                kind: .linux,
                label: "linux",
                subtitle: linuxSubtitle,
                referenceValue: "linux",
                iconName: "terminal"
            )
        ))

        // 2. Active Studio project files & folders
        if let activeProject {
            let relativeFiles = LCStudioProjectStore.listRelativeFiles(projectId: activeProject.id)
            var folderSet: Set<String> = []

            for relPath in relativeFiles {
                let components = relPath.split(separator: "/").map(String.init)
                if components.count > 1 {
                    var prefixPath = ""
                    for idx in 0..<(components.count - 1) {
                        prefixPath = prefixPath.isEmpty ? components[idx] : "\(prefixPath)/\(components[idx])"
                        folderSet.insert(prefixPath)
                    }
                }
                let fileName = components.last ?? relPath
                let parentHint = components.count > 1
                    ? components.dropLast().joined(separator: "/")
                    : activeProject.name
                candidates.append((
                    priorityBias: 2,
                    mention: LCAgentContextMention(
                        kind: .file,
                        label: fileName,
                        subtitle: parentHint,
                        referenceValue: relPath,
                        iconName: iconForFilePath(relPath)
                    )
                ))
            }

            for folder in folderSet.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
                let folderName = folder.split(separator: "/").last.map(String.init) ?? folder
                candidates.append((
                    priorityBias: 3,
                    mention: LCAgentContextMention(
                        kind: .folder,
                        label: "\(folderName)/",
                        subtitle: folder,
                        referenceValue: folder,
                        iconName: "folder.fill"
                    )
                ))
            }
        }

        // 3. Installed LiveContainer apps
        let sharedModel = DataManager.shared.model
        var installedApps = sharedModel.apps + sharedModel.arm32EmuApps
        if sharedModel.isHiddenAppUnlocked {
            installedApps.append(contentsOf: sharedModel.hiddenApps)
        }
        var seenAppIds: Set<String> = []
        for app in installedApps {
            let ref = app.bundleIdentifier.isEmpty ? app.displayName : app.bundleIdentifier
            guard !ref.isEmpty, seenAppIds.insert(ref).inserted else { continue }
            candidates.append((
                priorityBias: 4,
                mention: LCAgentContextMention(
                    kind: .app,
                    label: app.displayName,
                    subtitle: "\(app.bundleIdentifier) • v\(app.version)",
                    referenceValue: ref,
                    iconName: "app.badge"
                )
            ))
        }

        // 4. Saved Binary Inspector dumps
        let availableDumps = dumps ?? LCDumpStore.shared.entries
        for entry in availableDumps {
            candidates.append((
                priorityBias: 5,
                mention: LCAgentContextMention(
                    kind: .dump,
                    label: entry.displayName,
                    subtitle: "\(entry.bundleIdentifier) • \(entry.architecture) • \(entry.totalObjCClasses) ObjC / \(entry.totalSwiftTypes) Swift",
                    referenceValue: entry.dumpId,
                    iconName: "cpu"
                )
            ))
        }

        let ranked: [LCAgentContextMention]
        if query.isEmpty {
            ranked = balancedDefaultMentions(from: candidates, maxCount: Self.maxMentionSuggestions)
        } else {
            var scored: [(score: Int, bias: Int, mention: LCAgentContextMention)] = []
            for item in candidates {
                if let matchScore = scoreMention(item.mention, query: query) {
                    scored.append((score: matchScore, bias: item.priorityBias, mention: item.mention))
                }
            }
            scored.sort { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score < rhs.score }
                if lhs.bias != rhs.bias { return lhs.bias < rhs.bias }
                return lhs.mention.label.localizedStandardCompare(rhs.mention.label) == .orderedAscending
            }
            ranked = Array(scored.prefix(Self.maxMentionSuggestions).map(\.mention))
        }

        return (tokenRange: tokenRange, suggestions: ranked)
    }

    // MARK: - On-Demand Mention Resolution (Send Time)

    /// Resolves explicitly attached mentions on-demand at send time into a bounded
    /// `<attached_mentions>...</attached_mentions>` block (24 KB per file, 64 KB total).
    static func resolveMentionsBlock(
        _ mentions: [LCAgentContextMention],
        activeProject: LCStudioProjectInfo?
    ) async -> String? {
        guard !mentions.isEmpty else { return nil }

        // Deduplicate while preserving insertion order
        var seen: Set<String> = []
        var uniqueMentions: [LCAgentContextMention] = []
        for mention in mentions where seen.insert(mention.id).inserted {
            uniqueMentions.append(mention)
        }
        guard !uniqueMentions.isEmpty else { return nil }

        let header = "<attached_mentions>\n"
        let footer = "\n</attached_mentions>"
        let overheadBytes = header.utf8.count + footer.utf8.count
        let budgetBytes = max(1_024, Self.maxTotalMentionsBytes - overheadBytes)

        var sections: [String] = []
        var usedBytes = 0
        var omittedCount = 0

        for (idx, mention) in uniqueMentions.enumerated() {
            let resolvedSection = await resolveSingleMention(mention, activeProject: activeProject)
            let scrubbedSection = LCAgentKeychain.scrubSecrets(from: resolvedSection)
            let separatorBytes = sections.isEmpty ? 0 : 2 // "\n\n"
            let remainingBytes = budgetBytes - usedBytes - separatorBytes

            if remainingBytes <= 128 {
                omittedCount = uniqueMentions.count - idx
                break
            }

            let sectionBytes = scrubbedSection.utf8.count
            if sectionBytes <= remainingBytes {
                sections.append(scrubbedSection)
                usedBytes += separatorBytes + sectionBytes
            } else {
                let truncated = Self.truncateUTF8(
                    scrubbedSection,
                    maxBytes: remainingBytes,
                    suffix: "\n...[truncated to stay within 64 KB attached mentions budget]"
                )
                sections.append(truncated)
                usedBytes += separatorBytes + truncated.utf8.count
                omittedCount = uniqueMentions.count - idx - 1
                break
            }
        }

        if omittedCount > 0 {
            let note = "<!-- \(omittedCount) additional mention(s) omitted due to 64 KB attached context cap -->"
            if usedBytes + 2 + note.utf8.count <= budgetBytes {
                sections.append(note)
            }
        }

        guard !sections.isEmpty else { return nil }
        return header + sections.joined(separator: "\n\n") + footer
    }

    // MARK: - Individual Mention Resolvers

    private static func resolveSingleMention(
        _ mention: LCAgentContextMention,
        activeProject: LCStudioProjectInfo?
    ) async -> String {
        switch mention.kind {
        case .file:
            return await resolveFileMention(mention, activeProject: activeProject)
        case .folder:
            return await resolveFolderMention(mention, activeProject: activeProject)
        case .app:
            return resolveAppMention(mention)
        case .dump:
            return await resolveDumpMention(mention)
        case .memory:
            return resolveMemoryMention(activeProject: activeProject)
        case .linux:
            return resolveLinuxMention()
        }
    }

    private static func resolveFileMention(
        _ mention: LCAgentContextMention,
        activeProject: LCStudioProjectInfo?
    ) async -> String {
        guard let project = activeProject else {
            return "<mention kind=\"file\" path=\"\(mention.referenceValue)\">\nNo active Studio project is selected.\n</mention>"
        }

        let projectId = project.id
        let relPath = mention.referenceValue
        let maxBytes = Self.maxFileBytes

        let body: String = await Task.detached(priority: .userInitiated) {
            do {
                let fileURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relPath)
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue else {
                    return "[File not found: \(relPath)]"
                }
                let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
                let slice = data.count > maxBytes ? data.prefix(maxBytes) : data[...]
                guard let text = String(data: Data(slice), encoding: .utf8) else {
                    return "[Binary file '\(relPath)' (\(data.count) bytes) — UTF-8 preview unavailable]"
                }
                if data.count > maxBytes {
                    return "\(text)\n...[truncated at \(maxBytes) bytes; total size \(data.count) bytes]"
                }
                return text
            } catch {
                return "[Unable to read '\(relPath)': \(error.localizedDescription)]"
            }
        }.value

        return "<mention kind=\"file\" project=\"\(project.name)\" path=\"\(relPath)\">\n\(body)\n</mention>"
    }

    private static func resolveFolderMention(
        _ mention: LCAgentContextMention,
        activeProject: LCStudioProjectInfo?
    ) async -> String {
        guard let project = activeProject else {
            return "<mention kind=\"folder\" path=\"\(mention.referenceValue)\">\nNo active Studio project is selected.\n</mention>"
        }

        let projectId = project.id
        let relPath = mention.referenceValue
        let maxEntries = Self.maxFolderEntries

        let listing: String = await Task.detached(priority: .userInitiated) {
            Self.enumerateFolderSync(projectId: projectId, relPath: relPath, maxEntries: maxEntries)
        }.value

        return "<mention kind=\"folder\" project=\"\(project.name)\" path=\"\(relPath)\">\n\(listing)\n</mention>"
    }

    nonisolated private static func enumerateFolderSync(
        projectId: String,
        relPath: String,
        maxEntries: Int
    ) -> String {
        do {
            let folderURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relPath)
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else {
                return "[Folder not found: \(relPath)]"
            }

            let canonicalFolder = folderURL.resolvingSymlinksInPath().standardizedFileURL.path
            let folderPrefix = canonicalFolder.hasSuffix("/") ? canonicalFolder : canonicalFolder + "/"

            guard let enumerator = fm.enumerator(
                at: folderURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                return "[Unable to enumerate folder: \(relPath)]"
            }

            let skippedNames: Set<String> = [
                ".build", ".git", ".DS_Store", ".venv", "node_modules", ".next", "__pycache__", "dist"
            ]

            var entries: [String] = []
            var totalCount = 0

            for case let itemURL as URL in enumerator {
                let name = itemURL.lastPathComponent
                if skippedNames.contains(name) {
                    if let vals = try? itemURL.resourceValues(forKeys: [.isDirectoryKey]), vals.isDirectory == true {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                guard let vals = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      vals.isSymbolicLink != true else {
                    continue
                }
                let resolvedPath = itemURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolvedPath.hasPrefix(folderPrefix) else { continue }
                let childRel = String(resolvedPath.dropFirst(folderPrefix.count))
                guard !childRel.isEmpty else { continue }

                totalCount += 1
                if entries.count < maxEntries {
                    let suffix = vals.isDirectory == true ? "/" : ""
                    entries.append("- \(childRel)\(suffix)")
                }
            }

            entries.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            if entries.isEmpty {
                return "(empty folder)"
            }
            var output = entries.joined(separator: "\n")
            if totalCount > maxEntries {
                output += "\n...(\(totalCount - maxEntries) more entries omitted)"
            }
            return output
        } catch {
            return "[Unable to list folder '\(relPath)': \(error.localizedDescription)]"
        }
    }

    private static func resolveAppMention(_ mention: LCAgentContextMention) -> String {
        let model = DataManager.shared.model
        var candidates = model.apps + model.arm32EmuApps
        if model.isHiddenAppUnlocked {
            candidates.append(contentsOf: model.hiddenApps)
        }

        let target = mention.referenceValue
        guard let app = candidates.first(where: {
            $0.bundleIdentifier == target || $0.displayName == mention.label
        }) else {
            return "<mention kind=\"app\" id=\"\(target)\">\nInstalled app '\(mention.label)' is not currently loaded.\n</mention>"
        }

        if (app.uiIsLocked || app.uiIsHidden) && !model.isHiddenAppUnlocked {
            return "<mention kind=\"app\" id=\"\(app.bundleIdentifier)\">\nApp '\(app.displayName)' is locked/hidden. Unlock hidden apps in LiveContainer to inspect details.\n</mention>"
        }

        var lines: [String] = [
            "Display Name: \(app.displayName)",
            "Bundle Identifier: \(app.bundleIdentifier)",
            "Version: \(app.version)"
        ]
        if let minOS = app.appInfo.minimumOSVersion(), !minOS.isEmpty {
            lines.append("Minimum OS: \(minOS)")
        }
        if let execName = app.appInfo.executableName(), !execName.isEmpty {
            lines.append("Executable: \(execName)")
        }
        if let relBundle = app.appInfo.relativeBundlePath, !relBundle.isEmpty {
            lines.append("Relative Bundle Path: \(relBundle)")
        }
        lines.append("Shared: \(app.uiIsShared ? "yes" : "no") | Running: \(app.isAppRunning ? "yes" : "no")")
        lines.append("JIT Needed: \(app.uiIsJITNeeded ? "yes" : "no") | Classic Mode: \(app.uiClassicMode ? "yes" : "no") | Debug Mode: \(app.uiDebugModeEnabled ? "yes" : "no")")
        if let selected = app.uiSelectedContainer {
            lines.append("Selected Data Container: \(selected.name) [\(selected.folderName)] (\(app.uiContainers.count) total)")
        } else if !app.uiContainers.isEmpty {
            lines.append("Data Containers: \(app.uiContainers.count)")
        }
        if let modFolder = app.uiModuleFolder, !modFolder.isEmpty {
            lines.append("Module Folder: \(modFolder)")
        }
        if !app.uiRemark.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("Remark: \(app.uiRemark.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        return "<mention kind=\"app\" id=\"\(app.bundleIdentifier)\">\n\(lines.joined(separator: "\n"))\n</mention>"
    }

    private static func resolveDumpMention(_ mention: LCAgentContextMention) async -> String {
        let dumpId = mention.referenceValue
        let store = LCDumpStore.shared

        if let summaryMD = try? await store.loadSummaryMarkdown(dumpId: dumpId) {
            let bounded = Self.truncateUTF8(
                summaryMD.trimmingCharacters(in: .whitespacesAndNewlines),
                maxBytes: 12 * 1024,
                suffix: "\n...[dump summary truncated; use dump_search / dump_read_file for details]"
            )
            return "<mention kind=\"dump\" dump_id=\"\(dumpId)\">\n\(bounded)\n</mention>"
        }

        if let manifest = try? await store.loadManifest(dumpId: dumpId) {
            var lines: [String] = [
                "Display Name: \(manifest.displayName)",
                "Bundle Identifier: \(manifest.bundleIdentifier)",
                "Version: \(manifest.version) (\(manifest.build))",
                "Profile: \(manifest.profile.displayName)",
                "Targets: \(manifest.targetCount) (Encrypted: \(manifest.encryptedTargets))",
                "ObjC: \(manifest.totalObjCClasses) classes, \(manifest.totalObjCProtocols) protocols, \(manifest.totalObjCCategories) categories",
                "Swift Types: \(manifest.totalSwiftTypes) | Symbols: \(manifest.totalSymbols) | Strings: \(manifest.totalStrings)"
            ]
            if !manifest.highlightEntitlements.isEmpty {
                lines.append("Highlight Entitlements: \(manifest.highlightEntitlements.prefix(12).joined(separator: ", "))")
            }
            if !manifest.targets.isEmpty {
                let targetNames = manifest.targets.prefix(10).map { "\($0.displayName) [\($0.architecture)]" }
                lines.append("Binaries: \(targetNames.joined(separator: ", "))")
            }
            return "<mention kind=\"dump\" dump_id=\"\(dumpId)\">\n\(lines.joined(separator: "\n"))\n</mention>"
        }

        return "<mention kind=\"dump\" dump_id=\"\(dumpId)\">\nSaved binary dump '\(mention.label)' (\(dumpId)) could not be loaded.\n</mention>"
    }

    private static func resolveMemoryMention(activeProject: LCStudioProjectInfo?) -> String {
        let manager = LCAgentMemoryManager.shared
        manager.ensureLoaded()
        let markdown = manager.readMemoryMarkdown()
        let bounded = Self.truncateUTF8(
            markdown.trimmingCharacters(in: .whitespacesAndNewlines),
            maxBytes: 8 * 1024,
            suffix: "\n...[MEMORY.md truncated; call agent_memory(action: \"search\") for more]"
        )
        let projectTag = activeProject.map { " active_project=\"\($0.id)\"" } ?? ""
        return "<mention kind=\"memory\"\(projectTag)>\n\(bounded)\n</mention>"
    }

    private static func resolveLinuxMention() -> String {
        let manager = LCLinuxWorkspaceManager.shared
        var lines: [String] = [
            "Runtime State: \(manager.runtimeState.statusText)",
            "Is Running: \(manager.isRunning ? "yes" : "no")",
            "Open Terminal Sessions: \(manager.sessions.count)",
            "Forwarded Ports: \(manager.forwardedPorts.count)"
        ]

        if let active = manager.activeContainer {
            lines.append("Active Container: \(active.name) (\(active.distro.displayName), installed: \(active.isInstalled ? "yes" : "no"), \(active.cpuCount) CPU / \(active.memoryLimitMB) MB RAM)")
            let enabledMounts = active.hostMounts.filter(\.enabled)
            if !enabledMounts.isEmpty {
                lines.append("Host Mounts:")
                for mount in enabledMounts.prefix(12) {
                    let mode = mount.readOnly ? "ro" : "rw"
                    lines.append("- \(mount.guestPath) -> \(mount.hostPath) (\(mode))")
                }
            }
        } else {
            lines.append("Active Container: none")
        }

        if !manager.containers.isEmpty {
            let names = manager.containers.prefix(8).map { "\($0.name) [\($0.distro.rawValue)\($0.isInstalled ? "" : ", not installed")]" }
            lines.append("Configured Systems: \(names.joined(separator: ", "))")
        }

        return "<mention kind=\"linux\">\n\(lines.joined(separator: "\n"))\n</mention>"
    }

    // MARK: - Ranking & Matching Helpers

    private static func makeBuiltinSuggestion(_ command: LCAgentBuiltinSlashCommand) -> LCAgentSlashSuggestion {
        LCAgentSlashSuggestion(
            id: "builtin:\(command.rawValue)",
            trigger: command.trigger,
            title: command.title,
            subtitle: command.subtitle,
            iconName: command.iconName,
            badge: "Built-in",
            kind: .builtin(command)
        )
    }

    private static func makeSkillSuggestion(_ skill: LCAgentSkillMetadata) -> LCAgentSlashSuggestion {
        let badge = skill.scope == .project ? "Project Skill" : "Global Skill"
        return LCAgentSlashSuggestion(
            id: "skill:\(skill.id)",
            trigger: "/\(skill.name)",
            title: skill.name,
            subtitle: skill.description,
            iconName: skill.scope == .project ? "sparkles.rectangle.stack" : "wand.and.stars",
            badge: badge,
            kind: .skill(skill)
        )
    }

    private static func scoreBuiltinCommand(_ command: LCAgentBuiltinSlashCommand, query: String) -> Int? {
        guard !query.isEmpty else { return 10 }
        let triggerName = String(command.trigger.dropFirst()).lowercased()
        if triggerName == query { return 0 }
        if triggerName.hasPrefix(query) { return 1 }
        if command.rawValue.lowercased().hasPrefix(query) { return 2 }
        if command.aliases.contains(where: { $0.hasPrefix(query) }) { return 3 }
        if command.title.lowercased().contains(query) { return 5 }
        if command.subtitle.lowercased().contains(query) { return 7 }
        return nil
    }

    private static func scoreSkill(_ skill: LCAgentSkillMetadata, query: String) -> Int? {
        let scopePenalty = (skill.scope == .project) ? 0 : 1
        guard !query.isEmpty else { return 12 + scopePenalty }
        let nameLower = skill.name.lowercased()
        if nameLower == query { return 0 }
        if nameLower.hasPrefix(query) { return 1 + scopePenalty }
        if nameLower.contains(query) { return 4 + scopePenalty }
        if skill.description.lowercased().contains(query) { return 6 + scopePenalty }
        return nil
    }

    private static func scoreMention(_ mention: LCAgentContextMention, query: String) -> Int? {
        let labelLower = mention.label.lowercased()
        let refLower = mention.referenceValue.lowercased()
        let subtitleLower = mention.subtitle.lowercased()
        let kindLower = mention.kind.rawValue

        if labelLower == query || refLower == query { return 0 }
        if labelLower.hasPrefix(query) { return 1 }
        if refLower.hasPrefix(query) { return 2 }
        if kindLower.hasPrefix(query) { return 3 }
        if labelLower.contains(query) { return 4 }
        if refLower.contains(query) { return 5 }
        if subtitleLower.contains(query) { return 6 }
        return nil
    }

    private static func balancedDefaultMentions(
        from candidates: [(priorityBias: Int, mention: LCAgentContextMention)],
        maxCount: Int
    ) -> [LCAgentContextMention] {
        var result: [LCAgentContextMention] = []
        var usedIds: Set<String> = []

        func appendMatching(_ predicate: (LCAgentContextMention) -> Bool, limit: Int) {
            var added = 0
            for item in candidates where added < limit && result.count < maxCount {
                guard predicate(item.mention), usedIds.insert(item.mention.id).inserted else { continue }
                result.append(item.mention)
                added += 1
            }
        }

        // Balanced mix when user just typed `@`: @memory, @linux, top files, folders, apps, dumps.
        appendMatching({ $0.kind == .memory || $0.kind == .linux }, limit: 2)
        appendMatching({ $0.kind == .file }, limit: 6)
        appendMatching({ $0.kind == .folder }, limit: 2)
        appendMatching({ $0.kind == .app }, limit: 3)
        appendMatching({ $0.kind == .dump }, limit: 3)

        // Backfill remaining slots up to maxCount if some categories are empty.
        if result.count < maxCount {
            appendMatching({ _ in true }, limit: maxCount - result.count)
        }
        return result
    }

    private static func iconForFilePath(_ path: String) -> String {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch ext {
        case "swift": return "swift"
        case "m", "mm", "h", "c", "cpp", "cc": return "doc.text.fill"
        case "json", "plist", "yaml", "yml", "toml": return "curlybraces"
        case "md", "txt": return "doc.plaintext"
        case "py", "js", "ts", "tsx", "jsx", "sh": return "chevron.left.forwardslash.chevron.right"
        case "png", "jpg", "jpeg", "webp", "svg": return "photo"
        default: return "doc"
        }
    }

    private nonisolated static func truncateUTF8(
        _ text: String,
        maxBytes: Int,
        suffix: String
    ) -> String {
        guard text.utf8.count > maxBytes else { return text }
        let suffixBytes = suffix.utf8.count
        let contentBudget = max(0, maxBytes - suffixBytes)
        var end = text.startIndex
        var bytes = 0
        for idx in text.indices {
            let charBytes = String(text[idx]).utf8.count
            if bytes + charBytes > contentBudget {
                break
            }
            bytes += charBytes
            end = text.index(after: idx)
        }
        return String(text[..<end]) + suffix
    }
}
