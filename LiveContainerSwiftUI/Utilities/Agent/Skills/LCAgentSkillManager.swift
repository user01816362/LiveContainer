//
//  LCAgentSkillManager.swift
//  LiveContainerSwiftUI
//
//  Implements the agentskills.io SKILL.md 3-tier progressive disclosure standard:
//  - Tier 1: Lean startup catalog (<available_skills>) with name, scope, and 1-line description.
//  - Tier 2: On-demand full SKILL.md instruction body + resource inventory (capped at 32 KB).
//  - Tier 3: Lazy resource reads inside scripts/, references/, assets/ with strict path guards.
//  Includes project (.agents/skills, .claude/skills) + global skill discovery, CRUD, and
//  the `skills_manage` agent tool definition and executor.
//

import Foundation
import Observation

// MARK: - Models & Errors

enum LCAgentSkillScope: String, Codable, Hashable, Sendable {
    case project
    case global

    var displayName: String {
        switch self {
        case .project:
            return "Project"
        case .global:
            return "Global"
        }
    }
}

struct LCAgentSkillMetadata: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let description: String
    let license: String?
    let compatibility: String?
    let metadata: [String: String]
    let allowedTools: [String]
    let scope: LCAgentSkillScope
    let directoryURL: URL
    let skillFileURL: URL
    let hasScripts: Bool
    let hasReferences: Bool
    let hasAssets: Bool

    init(
        name: String,
        description: String,
        license: String? = nil,
        compatibility: String? = nil,
        metadata: [String: String] = [:],
        allowedTools: [String] = [],
        scope: LCAgentSkillScope,
        directoryURL: URL,
        skillFileURL: URL,
        hasScripts: Bool = false,
        hasReferences: Bool = false,
        hasAssets: Bool = false
    ) {
        self.id = "\(scope.rawValue):\(name)"
        self.name = name
        self.description = description
        self.license = license
        self.compatibility = compatibility
        self.metadata = metadata
        self.allowedTools = allowedTools
        self.scope = scope
        self.directoryURL = directoryURL
        self.skillFileURL = skillFileURL
        self.hasScripts = hasScripts
        self.hasReferences = hasReferences
        self.hasAssets = hasAssets
    }
}

enum LCAgentSkillError: LocalizedError, Sendable {
    case invalidSkillName(String)
    case invalidDescription(String)
    case invalidCompatibility(String)
    case missingProjectRoot
    case skillNotFound(String)
    case skillAlreadyExists(String)
    case invalidFrontmatter(String)
    case unsafeResourcePath(String)
    case resourceNotFound(String)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidSkillName(let name):
            return "Invalid skill name '\(name)'. Must be 1–64 lowercase letters, digits, or single hyphens, with no leading/trailing hyphen or '--'."
        case .invalidDescription(let reason):
            return "Invalid skill description: \(reason)"
        case .invalidCompatibility(let reason):
            return "Invalid skill compatibility: \(reason)"
        case .missingProjectRoot:
            return "No active project workspace is selected for project-scoped skills."
        case .skillNotFound(let name):
            return "Skill '\(name)' was not found."
        case .skillAlreadyExists(let name):
            return "Skill '\(name)' already exists. Use action 'update' to modify it."
        case .invalidFrontmatter(let reason):
            return "Malformed SKILL.md frontmatter: \(reason)"
        case .unsafeResourcePath(let path):
            return "Blocked unsafe or out-of-skill resource path: '\(path)'."
        case .resourceNotFound(let path):
            return "Skill resource not found: '\(path)'."
        case .ioFailed(let detail):
            return "Skill storage I/O error: \(detail)"
        }
    }
}

// MARK: - Skill Manager

@MainActor
@Observable
final class LCAgentSkillManager {
    static let shared = LCAgentSkillManager()

    private(set) var skills: [LCAgentSkillMetadata] = []

    nonisolated static let maxNameLength = 64
    nonisolated static let maxDescriptionLength = 1_024
    nonisolated static let maxCompatibilityLength = 500
    nonisolated static let maxTier2BodyBytes = 32 * 1024
    nonisolated static let maxTier3ResourceBytes = 32 * 1024
    nonisolated static let maxWriteResourceBytes = 256 * 1024
    nonisolated static let maxListedResources = 200

    var globalSkillsDirectory: URL {
        LCPath.agentDataPath.appendingPathComponent("Skills", isDirectory: true)
    }

    private init() {}

    // MARK: - Validation

    nonisolated static func isValidSkillName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= maxNameLength else { return false }
        guard !name.hasPrefix("-"), !name.hasSuffix("-"), !name.contains("--") else {
            return false
        }
        guard !name.contains("/"), !name.contains("\\"), !name.contains("\0") else {
            return false
        }
        for scalar in name.unicodeScalars {
            if scalar == "-" { continue }
            if scalar.properties.numericType == .decimal { continue }
            if scalar.properties.isAlphabetic {
                if scalar.properties.isCased && !scalar.properties.isLowercase {
                    return false
                }
                continue
            }
            return false
        }
        return true
    }

    // MARK: - Discovery (Project Overrides Global)

    @discardableResult
    func discoverSkills(projectRoot: URL?) -> [LCAgentSkillMetadata] {
        let discovered = Self.scanSkillsFromDisk(
            projectRoot: projectRoot,
            globalSkillsRoot: globalSkillsDirectory
        )
        self.skills = discovered
        return discovered
    }

    // MARK: - Tier 1: Lean Startup Catalog

    /// Returns a compact `<available_skills>` block listing ONLY skill names, scopes,
    /// and 1-line descriptions — never full `SKILL.md` bodies.
    func tier1CatalogForPrompt(projectRoot: URL?, maxSkills: Int = 30) -> String? {
        let discovered = discoverSkills(projectRoot: projectRoot)
        guard !discovered.isEmpty else { return nil }

        let limit = max(1, maxSkills)
        let shown = discovered.prefix(limit)
        var lines: [String] = ["<available_skills>"]
        for skill in shown {
            let oneLineDesc = Self.collapseToSingleLine(skill.description, maxChars: 180)
            lines.append("- /\(skill.name) [\(skill.scope.rawValue)]: \(oneLineDesc)")
        }
        if discovered.count > limit {
            lines.append("- (+\(discovered.count - limit) more skills; call skills_manage(action: \"list\") to view all)")
        }
        lines.append("Before following a matching skill, call skills_manage(action: \"read\", name: \"<skill-name>\") to load its full instructions.")
        lines.append("</available_skills>")
        return lines.joined(separator: "\n")
    }

    // MARK: - Tier 2: Full Skill Activation

    func loadSkillInstructions(
        name: String,
        projectRoot: URL?
    ) throws -> (metadata: LCAgentSkillMetadata, body: String, resourcePaths: [String]) {
        let normalized = Self.normalizeSkillLookupName(name)
        guard Self.isValidSkillName(normalized) else {
            throw LCAgentSkillError.invalidSkillName(name)
        }

        let discovered = discoverSkills(projectRoot: projectRoot)
        guard let skill = discovered.first(where: { $0.name == normalized }) else {
            throw LCAgentSkillError.skillNotFound(normalized)
        }

        let rawContent: String
        do {
            rawContent = try String(contentsOf: skill.skillFileURL, encoding: .utf8)
        } catch {
            throw LCAgentSkillError.ioFailed(error.localizedDescription)
        }

        let parsed = try Self.parseSkillMarkdown(rawContent)
        let boundedBody = Self.truncateUTF8(
            parsed.body.trimmingCharacters(in: .whitespacesAndNewlines),
            maxBytes: Self.maxTier2BodyBytes
        )
        let resources = Self.listSkillResources(in: skill.directoryURL)
        return (metadata: skill, body: boundedBody, resourcePaths: resources)
    }

    // MARK: - Tier 3: Lazy Resource Reader

    func readSkillResource(
        name: String,
        relativePath: String,
        projectRoot: URL?
    ) throws -> String {
        let normalized = Self.normalizeSkillLookupName(name)
        guard Self.isValidSkillName(normalized) else {
            throw LCAgentSkillError.invalidSkillName(name)
        }

        let discovered = discoverSkills(projectRoot: projectRoot)
        guard let skill = discovered.first(where: { $0.name == normalized }) else {
            throw LCAgentSkillError.skillNotFound(normalized)
        }

        let resourceURL = try Self.resolveSafeSkillPath(
            relativePath: relativePath,
            inside: skill.directoryURL,
            mustExist: true
        )

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resourceURL.path, isDirectory: &isDir),
              !isDir.boolValue else {
            throw LCAgentSkillError.resourceNotFound(relativePath)
        }

        let data: Data
        do {
            data = try Data(contentsOf: resourceURL, options: [.mappedIfSafe])
        } catch {
            throw LCAgentSkillError.ioFailed(error.localizedDescription)
        }

        let slice = data.count > Self.maxTier3ResourceBytes
            ? data.prefix(Self.maxTier3ResourceBytes)
            : data[...]
        guard let text = String(data: Data(slice), encoding: .utf8) else {
            return "[Binary resource '\(relativePath)' (\(data.count) bytes) — UTF-8 preview unavailable.]"
        }

        let scrubbed = LCAgentKeychain.scrubSecrets(from: text)
        if data.count > Self.maxTier3ResourceBytes {
            return "\(scrubbed)\n\n...[truncated at \(Self.maxTier3ResourceBytes) bytes; total size \(data.count) bytes]"
        }
        return scrubbed
    }

    // MARK: - CRUD Operations

    @discardableResult
    func createOrUpdateSkill(
        name: String,
        description: String,
        body: String,
        scope: LCAgentSkillScope = .global,
        projectRoot: URL? = nil,
        license: String? = nil,
        compatibility: String? = nil,
        metadata: [String: String] = [:],
        allowedTools: [String] = [],
        overwrite: Bool = true
    ) throws -> LCAgentSkillMetadata {
        let normalized = Self.normalizeSkillLookupName(name)
        guard Self.isValidSkillName(normalized) else {
            throw LCAgentSkillError.invalidSkillName(name)
        }

        let cleanDescription = LCAgentKeychain.scrubSecrets(
            from: description.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard !cleanDescription.isEmpty else {
            throw LCAgentSkillError.invalidDescription("Description must not be empty.")
        }
        guard cleanDescription.count <= Self.maxDescriptionLength else {
            throw LCAgentSkillError.invalidDescription(
                "Description exceeds maximum length of \(Self.maxDescriptionLength) characters."
            )
        }

        let cleanLicense = license?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
            .map { LCAgentKeychain.scrubSecrets(from: $0) }

        let cleanCompatibility = compatibility?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
            .map { LCAgentKeychain.scrubSecrets(from: $0) }
        if let cleanCompatibility, cleanCompatibility.count > Self.maxCompatibilityLength {
            throw LCAgentSkillError.invalidCompatibility(
                "Compatibility exceeds maximum length of \(Self.maxCompatibilityLength) characters."
            )
        }

        var cleanMetadata: [String: String] = [:]
        for (k, v) in metadata {
            let key = k.trimmingCharacters(in: .whitespacesAndNewlines)
            let val = LCAgentKeychain.scrubSecrets(from: v.trimmingCharacters(in: .whitespacesAndNewlines))
            if !key.isEmpty && !val.isEmpty {
                cleanMetadata[key] = val
            }
        }

        let cleanAllowedTools = allowedTools
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let cleanBody = LCAgentKeychain.scrubSecrets(from: body)

        let baseDir: URL
        switch scope {
        case .project:
            guard let projectRoot else {
                throw LCAgentSkillError.missingProjectRoot
            }
            baseDir = projectRoot
                .appendingPathComponent(".agents", isDirectory: true)
                .appendingPathComponent("skills", isDirectory: true)
        case .global:
            baseDir = globalSkillsDirectory
        }

        let fm = FileManager.default
        do {
            try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
        } catch {
            throw LCAgentSkillError.ioFailed(error.localizedDescription)
        }

        let skillDir = baseDir.appendingPathComponent(normalized, isDirectory: true)
        let skillFileURL = skillDir.appendingPathComponent("SKILL.md")

        let canonicalBase = baseDir.resolvingSymlinksInPath().standardizedFileURL.path
        let basePrefix = canonicalBase.hasSuffix("/") ? canonicalBase : canonicalBase + "/"
        let canonicalTarget = skillDir.standardizedFileURL.path
        guard canonicalTarget.hasPrefix(basePrefix) else {
            throw LCAgentSkillError.invalidSkillName(name)
        }

        if !overwrite && fm.fileExists(atPath: skillFileURL.path) {
            throw LCAgentSkillError.skillAlreadyExists(normalized)
        }

        let markdown = Self.renderSkillMarkdown(
            name: normalized,
            description: cleanDescription,
            license: cleanLicense,
            compatibility: cleanCompatibility,
            metadata: cleanMetadata,
            allowedTools: cleanAllowedTools,
            body: cleanBody
        )

        do {
            try fm.createDirectory(at: skillDir, withIntermediateDirectories: true)
            try markdown.write(to: skillFileURL, atomically: true, encoding: .utf8)
        } catch {
            throw LCAgentSkillError.ioFailed(error.localizedDescription)
        }

        let refreshed = discoverSkills(projectRoot: projectRoot)
        if let found = refreshed.first(where: { $0.name == normalized && $0.scope == scope }) {
            return found
        }
        return LCAgentSkillMetadata(
            name: normalized,
            description: cleanDescription,
            license: cleanLicense,
            compatibility: cleanCompatibility,
            metadata: cleanMetadata,
            allowedTools: cleanAllowedTools,
            scope: scope,
            directoryURL: skillDir,
            skillFileURL: skillFileURL,
            hasScripts: Self.directoryHasEntries(skillDir.appendingPathComponent("scripts", isDirectory: true)),
            hasReferences: Self.directoryHasEntries(skillDir.appendingPathComponent("references", isDirectory: true)),
            hasAssets: Self.directoryHasEntries(skillDir.appendingPathComponent("assets", isDirectory: true))
        )
    }

    func deleteSkill(
        name: String,
        scope: LCAgentSkillScope?,
        projectRoot: URL?
    ) throws {
        let normalized = Self.normalizeSkillLookupName(name)
        guard Self.isValidSkillName(normalized) else {
            throw LCAgentSkillError.invalidSkillName(name)
        }

        let fm = FileManager.default
        let targetSkill: LCAgentSkillMetadata

        if let scope {
            let candidates: [URL]
            switch scope {
            case .project:
                guard let projectRoot else {
                    throw LCAgentSkillError.missingProjectRoot
                }
                candidates = [
                    projectRoot.appendingPathComponent(".agents/skills", isDirectory: true),
                    projectRoot.appendingPathComponent(".claude/skills", isDirectory: true)
                ]
            case .global:
                candidates = [globalSkillsDirectory]
            }

            var matched: LCAgentSkillMetadata?
            for root in candidates {
                for item in Self.scanSkillsInRoot(root, scope: scope) where item.name == normalized {
                    matched = item
                    break
                }
                if matched != nil { break }
            }
            guard let found = matched else {
                throw LCAgentSkillError.skillNotFound("\(scope.rawValue):\(normalized)")
            }
            targetSkill = found
        } else {
            let discovered = discoverSkills(projectRoot: projectRoot)
            guard let found = discovered.first(where: { $0.name == normalized }) else {
                throw LCAgentSkillError.skillNotFound(normalized)
            }
            targetSkill = found
        }

        let parentRoot = targetSkill.directoryURL.deletingLastPathComponent()
            .resolvingSymlinksInPath().standardizedFileURL.path
        let parentPrefix = parentRoot.hasSuffix("/") ? parentRoot : parentRoot + "/"
        let resolvedSkillDir = targetSkill.directoryURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolvedSkillDir.hasPrefix(parentPrefix) else {
            throw LCAgentSkillError.unsafeResourcePath(targetSkill.directoryURL.lastPathComponent)
        }

        do {
            if fm.fileExists(atPath: targetSkill.directoryURL.path) {
                try fm.removeItem(at: targetSkill.directoryURL)
            }
        } catch {
            throw LCAgentSkillError.ioFailed(error.localizedDescription)
        }

        _ = discoverSkills(projectRoot: projectRoot)
    }

    @discardableResult
    func writeSkillResource(
        name: String,
        relativePath: String,
        content: String,
        projectRoot: URL?
    ) throws -> String {
        let normalized = Self.normalizeSkillLookupName(name)
        guard Self.isValidSkillName(normalized) else {
            throw LCAgentSkillError.invalidSkillName(name)
        }

        let trimmedRel = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedRel.caseInsensitiveCompare("SKILL.md") == .orderedSame {
            throw LCAgentSkillError.unsafeResourcePath("Use 'update' instead of 'write_resource' to edit SKILL.md.")
        }

        let discovered = discoverSkills(projectRoot: projectRoot)
        guard let skill = discovered.first(where: { $0.name == normalized }) else {
            throw LCAgentSkillError.skillNotFound(normalized)
        }

        let targetURL = try Self.resolveSafeSkillPath(
            relativePath: trimmedRel,
            inside: skill.directoryURL,
            mustExist: false
        )

        let scrubbed = LCAgentKeychain.scrubSecrets(from: content)
        guard let data = scrubbed.data(using: .utf8) else {
            throw LCAgentSkillError.ioFailed("Failed to encode resource as UTF-8.")
        }
        guard data.count <= Self.maxWriteResourceBytes else {
            throw LCAgentSkillError.ioFailed(
                "Resource content exceeds maximum size of \(Self.maxWriteResourceBytes) bytes."
            )
        }

        let fm = FileManager.default
        do {
            try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: targetURL, options: .atomic)
        } catch {
            throw LCAgentSkillError.ioFailed(error.localizedDescription)
        }

        _ = discoverSkills(projectRoot: projectRoot)
        return trimmedRel
    }

    // MARK: - Tool Definition & Executor

    nonisolated static let skillsManageToolDefinition = LCAgentToolDefinition(
        name: "skills_manage",
        description: "Manage agentskills.io SKILL.md reusable workflows across project (.agents/skills, .claude/skills) and global AgentData/Skills directories. Supports progressive disclosure: 'list' available skills, 'read' a skill's full instructions & resource paths (Tier 2), 'read_resource' for scripts/references/assets (Tier 3), 'create' or 'update' a SKILL.md, 'write_resource' to add helper files, and 'delete' (requires confirm=true).",
        inputSchema: schema(
            properties: [
                "action": enumProp(
                    ["list", "read", "read_resource", "create", "update", "delete", "write_resource"],
                    "Skill management action to perform."
                ),
                "name": prop("string", "Skill name (1–64 lowercase letters, digits, hyphens; e.g. 'swift-testing')."),
                "scope": enumProp(
                    ["project", "global"],
                    "Target skill scope for 'create', 'update', or 'delete' (defaults to 'global' for create/update)."
                ),
                "description": prop("string", "Concise skill description explaining what the skill does and when to use it (max 1024 chars; required for 'create')."),
                "body": prop("string", "Markdown instructions body for SKILL.md ('create' or 'update')."),
                "license": prop("string", "Optional license identifier (e.g. 'MIT', 'Apache-2.0')."),
                "compatibility": prop("string", "Optional environment compatibility note (max 500 chars)."),
                "allowed_tools": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "description": .string("Optional list of pre-approved tool names for this skill.")
                ]),
                "metadata": .object([
                    "type": .string("object"),
                    "description": .string("Optional key-value string metadata pairs stored in frontmatter.")
                ]),
                "relative_path": prop("string", "Relative resource path inside the skill folder (e.g. 'references/guide.md' or 'scripts/check.sh') for 'read_resource' or 'write_resource'."),
                "content": prop("string", "UTF-8 file content to write for 'write_resource'."),
                "confirm": prop("boolean", "Must be explicitly true for destructive 'delete'.")
            ],
            required: ["action"]
        ),
        executionMode: .serialMutating,
        group: .core,
        deferLoading: false
    )

    func executeSkillsManage(
        args: [String: LCJSONValue],
        projectRoot: URL?
    ) async -> LCAgentToolExecutionOutcome {
        let action = (args["action"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        guard !action.isEmpty else {
            return Self.errorOutcome("Missing required parameter 'action'.")
        }

        switch action {
        case "list":
            let discovered = discoverSkills(projectRoot: projectRoot)
            let items: [[String: Any]] = discovered.map { Self.metadataDictionary($0) }
            return Self.jsonOutcome([
                "ok": true,
                "count": items.count,
                "has_project_root": projectRoot != nil,
                "skills": items
            ])

        case "read":
            let name = (args["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                return Self.errorOutcome("Missing required parameter 'name' for action 'read'.")
            }
            do {
                let loaded = try loadSkillInstructions(name: name, projectRoot: projectRoot)
                return Self.jsonOutcome([
                    "ok": true,
                    "skill": Self.metadataDictionary(loaded.metadata),
                    "resource_paths": loaded.resourcePaths,
                    "instructions": loaded.body
                ])
            } catch {
                return Self.errorOutcome(error.localizedDescription)
            }

        case "read_resource":
            let name = (args["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let relPath = (args["relative_path"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                return Self.errorOutcome("Missing required parameter 'name' for action 'read_resource'.")
            }
            guard !relPath.isEmpty else {
                return Self.errorOutcome("Missing required parameter 'relative_path' for action 'read_resource'.")
            }
            do {
                let content = try readSkillResource(name: name, relativePath: relPath, projectRoot: projectRoot)
                return Self.jsonOutcome([
                    "ok": true,
                    "name": Self.normalizeSkillLookupName(name),
                    "relative_path": relPath,
                    "content": content
                ])
            } catch {
                return Self.errorOutcome(error.localizedDescription)
            }

        case "create", "update":
            let name = (args["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                return Self.errorOutcome("Missing required parameter 'name' for action '\(action)'.")
            }

            let explicitScope: LCAgentSkillScope?
            if let rawScope = args["scope"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !rawScope.isEmpty {
                guard let parsedScope = LCAgentSkillScope(rawValue: rawScope) else {
                    return Self.errorOutcome("Invalid scope '\(rawScope)'. Use 'project' or 'global'.")
                }
                explicitScope = parsedScope
            } else {
                explicitScope = nil
            }

            let isUpdate = (action == "update")
            let normalized = Self.normalizeSkillLookupName(name)
            let existing = discoverSkills(projectRoot: projectRoot).first(where: {
                $0.name == normalized && (explicitScope == nil || $0.scope == explicitScope)
            })

            if isUpdate && existing == nil {
                return Self.errorOutcome("Skill '\(normalized)' was not found to update. Use action 'create' to make a new skill.")
            }

            let targetScope = explicitScope ?? existing?.scope ?? .global

            var existingBody = ""
            if let existing, let raw = try? String(contentsOf: existing.skillFileURL, encoding: .utf8),
               let parsed = try? Self.parseSkillMarkdown(raw) {
                existingBody = parsed.body
            }

            let description = args["description"]?.stringValue ?? existing?.description ?? ""
            let body = args["body"]?.stringValue ?? existingBody
            let license = args["license"]?.stringValue ?? existing?.license
            let compatibility = args["compatibility"]?.stringValue ?? existing?.compatibility

            var metadata = existing?.metadata ?? [:]
            if let metaObj = args["metadata"]?.objectValue {
                metadata = [:]
                for (k, v) in metaObj {
                    if let str = v.stringValue {
                        metadata[k] = str
                    } else if let intVal = v.intValue {
                        metadata[k] = String(intVal)
                    } else if let boolVal = v.boolValue {
                        metadata[k] = boolVal ? "true" : "false"
                    }
                }
            }

            var allowedTools = existing?.allowedTools ?? []
            if let arr = args["allowed_tools"]?.arrayValue {
                allowedTools = arr.compactMap { $0.stringValue }
            } else if let str = args["allowed_tools"]?.stringValue {
                allowedTools = str.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            }

            do {
                let saved = try createOrUpdateSkill(
                    name: normalized,
                    description: description,
                    body: body,
                    scope: targetScope,
                    projectRoot: projectRoot,
                    license: license,
                    compatibility: compatibility,
                    metadata: metadata,
                    allowedTools: allowedTools,
                    overwrite: isUpdate
                )
                return Self.jsonOutcome([
                    "ok": true,
                    "action": action,
                    "skill": Self.metadataDictionary(saved)
                ])
            } catch {
                return Self.errorOutcome(error.localizedDescription)
            }

        case "delete":
            let name = (args["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                return Self.errorOutcome("Missing required parameter 'name' for action 'delete'.")
            }
            guard args["confirm"]?.boolValue == true else {
                return Self.errorOutcome("Deleting a skill is destructive and requires 'confirm': true.")
            }

            let explicitScope: LCAgentSkillScope?
            if let rawScope = args["scope"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !rawScope.isEmpty {
                guard let parsedScope = LCAgentSkillScope(rawValue: rawScope) else {
                    return Self.errorOutcome("Invalid scope '\(rawScope)'. Use 'project' or 'global'.")
                }
                explicitScope = parsedScope
            } else {
                explicitScope = nil
            }

            do {
                try deleteSkill(name: name, scope: explicitScope, projectRoot: projectRoot)
                return Self.jsonOutcome([
                    "ok": true,
                    "deleted": Self.normalizeSkillLookupName(name),
                    "scope": explicitScope?.rawValue ?? "auto"
                ])
            } catch {
                return Self.errorOutcome(error.localizedDescription)
            }

        case "write_resource":
            let name = (args["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let relPath = (args["relative_path"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                return Self.errorOutcome("Missing required parameter 'name' for action 'write_resource'.")
            }
            guard !relPath.isEmpty else {
                return Self.errorOutcome("Missing required parameter 'relative_path' for action 'write_resource'.")
            }
            guard let content = args["content"]?.stringValue else {
                return Self.errorOutcome("Missing required parameter 'content' for action 'write_resource'.")
            }
            do {
                let written = try writeSkillResource(
                    name: name,
                    relativePath: relPath,
                    content: content,
                    projectRoot: projectRoot
                )
                return Self.jsonOutcome([
                    "ok": true,
                    "name": Self.normalizeSkillLookupName(name),
                    "relative_path": written,
                    "bytes": content.utf8.count
                ])
            } catch {
                return Self.errorOutcome(error.localizedDescription)
            }

        default:
            return Self.errorOutcome(
                "Unknown skills_manage action '\(action)'. Allowed: list, read, read_resource, create, update, delete, write_resource."
            )
        }
    }

    // MARK: - Disk Scanning & Path Security

    private nonisolated static func scanSkillsFromDisk(
        projectRoot: URL?,
        globalSkillsRoot: URL
    ) -> [LCAgentSkillMetadata] {
        var byName: [String: LCAgentSkillMetadata] = [:]

        // Scan lowest precedence first so project skills cleanly override global skills.
        let globalSkills = scanSkillsInRoot(globalSkillsRoot, scope: .global)
        for skill in globalSkills {
            byName[skill.name] = skill
        }

        if let projectRoot {
            let claudeRoot = projectRoot
                .appendingPathComponent(".claude", isDirectory: true)
                .appendingPathComponent("skills", isDirectory: true)
            for skill in scanSkillsInRoot(claudeRoot, scope: .project) {
                byName[skill.name] = skill
            }

            let agentsRoot = projectRoot
                .appendingPathComponent(".agents", isDirectory: true)
                .appendingPathComponent("skills", isDirectory: true)
            for skill in scanSkillsInRoot(agentsRoot, scope: .project) {
                byName[skill.name] = skill
            }
        }

        return byName.values.sorted { lhs, rhs in
            lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private nonisolated static func scanSkillsInRoot(
        _ rootURL: URL,
        scope: LCAgentSkillScope
    ) -> [LCAgentSkillMetadata] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

        guard let entries = try? fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var found: [LCAgentSkillMetadata] = []
        for dirURL in entries {
            guard let values = try? dirURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true,
                  values.isSymbolicLink != true else {
                continue
            }

            let canonicalDir = dirURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard canonicalDir.hasPrefix(rootPrefix) else { continue }

            let skillFileURL = dirURL.appendingPathComponent("SKILL.md")
            guard fm.fileExists(atPath: skillFileURL.path) else { continue }

            if let fileVals = try? skillFileURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
               fileVals.isSymbolicLink == true {
                continue
            }

            guard let rawText = try? String(contentsOf: skillFileURL, encoding: .utf8),
                  let parsed = try? parseSkillMarkdown(rawText) else {
                continue
            }

            let candidateName = parsed.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidSkillName(candidateName) else { continue }

            let cleanDesc = parsed.description.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanDesc.isEmpty else { continue }
            let boundedDesc = cleanDesc.count > maxDescriptionLength
                ? String(cleanDesc.prefix(maxDescriptionLength))
                : cleanDesc

            let boundedCompat: String?
            if let compat = parsed.compatibility?.trimmingCharacters(in: .whitespacesAndNewlines), !compat.isEmpty {
                boundedCompat = compat.count > maxCompatibilityLength
                    ? String(compat.prefix(maxCompatibilityLength))
                    : compat
            } else {
                boundedCompat = nil
            }

            let item = LCAgentSkillMetadata(
                name: candidateName,
                description: boundedDesc,
                license: parsed.license?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                compatibility: boundedCompat,
                metadata: parsed.metadata,
                allowedTools: parsed.allowedTools,
                scope: scope,
                directoryURL: dirURL.standardizedFileURL,
                skillFileURL: skillFileURL.standardizedFileURL,
                hasScripts: directoryHasEntries(dirURL.appendingPathComponent("scripts", isDirectory: true)),
                hasReferences: directoryHasEntries(dirURL.appendingPathComponent("references", isDirectory: true)),
                hasAssets: directoryHasEntries(dirURL.appendingPathComponent("assets", isDirectory: true))
            )
            found.append(item)
        }

        return found
    }

    private nonisolated static func directoryHasEntries(_ url: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        guard let items = try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        return !items.isEmpty
    }

    private nonisolated static func listSkillResources(in skillDir: URL) -> [String] {
        let fm = FileManager.default
        let canonicalSkillDir = skillDir.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalSkillDir.hasSuffix("/") ? canonicalSkillDir : canonicalSkillDir + "/"

        let resourceFolders = ["scripts", "references", "assets"]
        var paths: [String] = []

        for folder in resourceFolders {
            let folderURL = skillDir.appendingPathComponent(folder, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            guard let enumerator = fm.enumerator(
                at: folderURL,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                continue
            }

            for case let fileURL as URL in enumerator {
                guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      vals.isSymbolicLink != true,
                      vals.isRegularFile == true else {
                    continue
                }
                let canonicalFile = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard canonicalFile.hasPrefix(rootPrefix) else { continue }
                let rel = String(canonicalFile.dropFirst(rootPrefix.count))
                if !rel.isEmpty {
                    paths.append(rel)
                    if paths.count >= maxListedResources {
                        return paths.sorted()
                    }
                }
            }
        }

        return paths.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private nonisolated static func resolveSafeSkillPath(
        relativePath: String,
        inside skillDir: URL,
        mustExist: Bool
    ) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw LCAgentSkillError.unsafeResourcePath(relativePath)
        }

        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else {
            throw LCAgentSkillError.unsafeResourcePath(relativePath)
        }
        for comp in components {
            if comp.isEmpty || comp == "." || comp == ".." {
                throw LCAgentSkillError.unsafeResourcePath(relativePath)
            }
        }

        let fm = FileManager.default
        let canonicalRootURL = skillDir.resolvingSymlinksInPath().standardizedFileURL
        let canonicalRoot = canonicalRootURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

        var cursor = canonicalRootURL
        for comp in components {
            cursor.appendPathComponent(comp)
            if fm.fileExists(atPath: cursor.path) {
                if let vals = try? cursor.resourceValues(forKeys: [.isSymbolicLinkKey]),
                   vals.isSymbolicLink == true {
                    throw LCAgentSkillError.unsafeResourcePath(relativePath)
                }
                let resolvedStep = cursor.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolvedStep.hasPrefix(rootPrefix) else {
                    throw LCAgentSkillError.unsafeResourcePath(relativePath)
                }
            }
        }

        let finalURL = cursor.standardizedFileURL
        guard finalURL.path.hasPrefix(rootPrefix) else {
            throw LCAgentSkillError.unsafeResourcePath(relativePath)
        }

        if fm.fileExists(atPath: finalURL.path) {
            let resolvedFinal = finalURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedFinal.hasPrefix(rootPrefix) else {
                throw LCAgentSkillError.unsafeResourcePath(relativePath)
            }
        } else if mustExist {
            throw LCAgentSkillError.resourceNotFound(relativePath)
        }

        return finalURL
    }

    // MARK: - SKILL.md YAML Frontmatter Parser & Renderer

    private struct ParsedSkillMarkdown: Sendable {
        let name: String
        let description: String
        let license: String?
        let compatibility: String?
        let metadata: [String: String]
        let allowedTools: [String]
        let body: String
    }

    private nonisolated static func parseSkillMarkdown(_ rawText: String) throws -> ParsedSkillMarkdown {
        var text = rawText
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let firstLine = lines.first,
              firstLine.trimmingCharacters(in: .whitespaces) == "---" else {
            throw LCAgentSkillError.invalidFrontmatter("File must start with '---' YAML frontmatter delimiter.")
        }

        var closingIndex: Int?
        for idx in 1..<lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "..." {
                closingIndex = idx
                break
            }
        }

        guard let endIdx = closingIndex else {
            throw LCAgentSkillError.invalidFrontmatter("Missing closing '---' frontmatter delimiter.")
        }

        let frontmatterLines = Array(lines[1..<endIdx])
        let bodyLines = (endIdx + 1 < lines.count) ? Array(lines[(endIdx + 1)...]) : []
        let body = bodyLines.joined(separator: "\n")

        var scalars: [String: String] = [:]
        var metadataMap: [String: String] = [:]
        var allowedToolsList: [String] = []

        var i = 0
        while i < frontmatterLines.count {
            let line = frontmatterLines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                i += 1
                continue
            }

            let indent = leadingSpaceCount(line)
            guard indent == 0, let colonIdx = line.firstIndex(of: ":") else {
                i += 1
                continue
            }

            let key = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces).lowercased()
            let rawValue = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)

            if key == "metadata" && rawValue.isEmpty {
                i += 1
                while i < frontmatterLines.count {
                    let subLine = frontmatterLines[i]
                    let subTrimmed = subLine.trimmingCharacters(in: .whitespaces)
                    if subTrimmed.isEmpty || subTrimmed.hasPrefix("#") {
                        i += 1
                        continue
                    }
                    if leadingSpaceCount(subLine) == 0 {
                        break
                    }
                    if let subColon = subTrimmed.firstIndex(of: ":") {
                        let subKey = unquoteYAMLScalar(String(subTrimmed[..<subColon]).trimmingCharacters(in: .whitespaces))
                        let subVal = unquoteYAMLScalar(String(subTrimmed[subTrimmed.index(after: subColon)...]).trimmingCharacters(in: .whitespaces))
                        if !subKey.isEmpty {
                            metadataMap[subKey] = subVal
                        }
                    }
                    i += 1
                }
                continue
            }

            if (key == "allowed-tools" || key == "allowed_tools") {
                if rawValue.isEmpty {
                    i += 1
                    while i < frontmatterLines.count {
                        let subLine = frontmatterLines[i]
                        let subTrimmed = subLine.trimmingCharacters(in: .whitespaces)
                        if subTrimmed.isEmpty || subTrimmed.hasPrefix("#") {
                            i += 1
                            continue
                        }
                        if leadingSpaceCount(subLine) == 0 && !subTrimmed.hasPrefix("-") {
                            break
                        }
                        if subTrimmed.hasPrefix("-") {
                            let item = unquoteYAMLScalar(String(subTrimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                            if !item.isEmpty {
                                allowedToolsList.append(item)
                            }
                        }
                        i += 1
                    }
                    continue
                } else {
                    allowedToolsList.append(contentsOf: parseAllowedToolsValue(rawValue))
                    i += 1
                    continue
                }
            }

            if rawValue == "|" || rawValue == "|-" || rawValue == "|+" ||
               rawValue == ">" || rawValue == ">-" || rawValue == ">+" {
                let isFolded = rawValue.hasPrefix(">")
                var blockLines: [String] = []
                var blockIndent: Int?
                i += 1
                while i < frontmatterLines.count {
                    let subLine = frontmatterLines[i]
                    let subTrimmed = subLine.trimmingCharacters(in: .whitespaces)
                    if subTrimmed.isEmpty {
                        blockLines.append("")
                        i += 1
                        continue
                    }
                    let subIndent = leadingSpaceCount(subLine)
                    if subIndent == 0 {
                        break
                    }
                    if blockIndent == nil {
                        blockIndent = subIndent
                    }
                    let dropCount = min(subIndent, blockIndent ?? subIndent)
                    blockLines.append(String(subLine.dropFirst(dropCount)))
                    i += 1
                }
                let joined: String
                if isFolded {
                    joined = foldYAMLBlock(blockLines)
                } else {
                    joined = blockLines.joined(separator: "\n")
                }
                scalars[key] = joined.trimmingCharacters(in: .newlines)
                continue
            }

            if !rawValue.isEmpty {
                var value = unquoteYAMLScalar(rawValue)
                // Handle plain multiline continuation lines indented under a non-quoted scalar.
                if !(rawValue.hasPrefix("\"") || rawValue.hasPrefix("'")) {
                    var continuations: [String] = [value]
                    var lookahead = i + 1
                    while lookahead < frontmatterLines.count {
                        let nextLine = frontmatterLines[lookahead]
                        let nextTrimmed = nextLine.trimmingCharacters(in: .whitespaces)
                        if nextTrimmed.isEmpty {
                            lookahead += 1
                            continue
                        }
                        if leadingSpaceCount(nextLine) > 0 && !nextTrimmed.hasPrefix("-") {
                            continuations.append(nextTrimmed)
                            lookahead += 1
                        } else {
                            break
                        }
                    }
                    value = continuations.joined(separator: " ")
                    i = lookahead
                } else {
                    i += 1
                }
                scalars[key] = value
                continue
            }

            i += 1
        }

        let name = scalars["name"] ?? ""
        let description = scalars["description"] ?? ""
        guard !name.isEmpty else {
            throw LCAgentSkillError.invalidFrontmatter("Missing required 'name' field.")
        }
        guard !description.isEmpty else {
            throw LCAgentSkillError.invalidFrontmatter("Missing required 'description' field.")
        }

        return ParsedSkillMarkdown(
            name: name,
            description: description,
            license: scalars["license"],
            compatibility: scalars["compatibility"],
            metadata: metadataMap,
            allowedTools: allowedToolsList,
            body: body
        )
    }

    private nonisolated static func renderSkillMarkdown(
        name: String,
        description: String,
        license: String?,
        compatibility: String?,
        metadata: [String: String],
        allowedTools: [String],
        body: String
    ) -> String {
        var lines: [String] = ["---"]
        lines.append("name: \(yamlScalar(name))")
        lines.append("description: \(yamlScalar(description))")
        if let license, !license.isEmpty {
            lines.append("license: \(yamlScalar(license))")
        }
        if let compatibility, !compatibility.isEmpty {
            lines.append("compatibility: \(yamlScalar(compatibility))")
        }
        if !allowedTools.isEmpty {
            lines.append("allowed-tools: \(yamlScalar(allowedTools.joined(separator: " ")))")
        }
        if !metadata.isEmpty {
            lines.append("metadata:")
            for key in metadata.keys.sorted() {
                if let val = metadata[key] {
                    lines.append("  \(yamlScalar(key)): \(yamlScalar(val))")
                }
            }
        }
        lines.append("---")
        lines.append("")
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBody.isEmpty {
            lines.append(trimmedBody)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private nonisolated static func yamlScalar(_ value: String) -> String {
        let needsQuotes = value.isEmpty
            || value.hasPrefix(" ")
            || value.hasSuffix(" ")
            || value.contains("\n")
            || value.contains(":")
            || value.contains("#")
            || value.contains("\"")
            || value.contains("'")
            || value.contains("[")
            || value.contains("]")
            || value.contains("{")
            || value.contains("}")
            || value.hasPrefix("-")
            || value.hasPrefix("?")
            || value.hasPrefix("*")
            || value.hasPrefix("&")
            || value.hasPrefix("!")
            || value.hasPrefix("|")
            || value.hasPrefix(">")
        guard needsQuotes else { return value }
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }

    private nonisolated static func unquoteYAMLScalar(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.count >= 2 && trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") {
            let inner = String(trimmed.dropFirst().dropLast())
            var result = ""
            var iterator = inner.makeIterator()
            while let ch = iterator.next() {
                if ch == "\\", let escaped = iterator.next() {
                    switch escaped {
                    case "n": result.append("\n")
                    case "r": result.append("\r")
                    case "t": result.append("\t")
                    case "\"": result.append("\"")
                    case "\\": result.append("\\")
                    default:
                        result.append("\\")
                        result.append(escaped)
                    }
                } else {
                    result.append(ch)
                }
            }
            return result
        }
        if trimmed.count >= 2 && trimmed.hasPrefix("'") && trimmed.hasSuffix("'") {
            let inner = String(trimmed.dropFirst().dropLast())
            return inner.replacingOccurrences(of: "''", with: "'")
        }
        return trimmed
    }

    private nonisolated static func parseAllowedToolsValue(_ raw: String) -> [String] {
        let cleaned = unquoteYAMLScalar(raw).trimmingCharacters(in: .whitespaces)
        if cleaned.hasPrefix("[") && cleaned.hasSuffix("]") {
            let inner = String(cleaned.dropFirst().dropLast())
            return inner
                .split(separator: ",")
                .map { unquoteYAMLScalar(String($0).trimmingCharacters(in: .whitespaces)) }
                .filter { !$0.isEmpty }
        }
        return cleaned
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    private nonisolated static func foldYAMLBlock(_ lines: [String]) -> String {
        var paragraphs: [String] = []
        var current: [String] = []
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !current.isEmpty {
                    paragraphs.append(current.joined(separator: " "))
                    current.removeAll()
                }
            } else {
                current.append(line.trimmingCharacters(in: .whitespaces))
            }
        }
        if !current.isEmpty {
            paragraphs.append(current.joined(separator: " "))
        }
        return paragraphs.joined(separator: "\n")
    }

    private nonisolated static func leadingSpaceCount(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " {
                count += 1
            } else if ch == "\t" {
                count += 2
            } else {
                break
            }
        }
        return count
    }

    // MARK: - Formatting & Schema Helpers

    private nonisolated static func normalizeSkillLookupName(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/") {
            trimmed.removeFirst()
        }
        return trimmed.lowercased()
    }

    private nonisolated static func collapseToSingleLine(_ text: String, maxChars: Int) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        if collapsed.count <= maxChars {
            return collapsed
        }
        let prefixCount = max(1, maxChars - 1)
        return String(collapsed.prefix(prefixCount)) + "…"
    }

    private nonisolated static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        let utf8 = text.utf8
        guard utf8.count > maxBytes else { return text }
        var end = text.startIndex
        var bytes = 0
        for idx in text.indices {
            let charBytes = String(text[idx]).utf8.count
            if bytes + charBytes > maxBytes {
                break
            }
            bytes += charBytes
            end = text.index(after: idx)
        }
        return String(text[..<end]) + "\n\n...[truncated at \(maxBytes) bytes]"
    }

    private nonisolated static func metadataDictionary(_ skill: LCAgentSkillMetadata) -> [String: Any] {
        var dict: [String: Any] = [
            "id": skill.id,
            "name": skill.name,
            "description": skill.description,
            "scope": skill.scope.rawValue,
            "has_scripts": skill.hasScripts,
            "has_references": skill.hasReferences,
            "has_assets": skill.hasAssets
        ]
        if let license = skill.license {
            dict["license"] = license
        }
        if let compatibility = skill.compatibility {
            dict["compatibility"] = compatibility
        }
        if !skill.metadata.isEmpty {
            dict["metadata"] = skill.metadata
        }
        if !skill.allowedTools.isEmpty {
            dict["allowed_tools"] = skill.allowedTools
        }
        return dict
    }

    private nonisolated static func jsonOutcome(_ object: [String: Any]) -> LCAgentToolExecutionOutcome {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return errorOutcome("Failed to serialize skills_manage response.")
        }
        return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: text))
    }

    private nonisolated static func errorOutcome(_ message: String) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: message), isError: true)
    }

    private nonisolated static func schema(
        properties: [String: LCJSONValue],
        required: [String]
    ) -> [String: LCJSONValue] {
        var dict: [String: LCJSONValue] = [
            "type": .string("object"),
            "properties": .object(properties)
        ]
        if !required.isEmpty {
            dict["required"] = .array(required.map { .string($0) })
        }
        return dict
    }

    private nonisolated static func prop(_ type: String, _ description: String) -> LCJSONValue {
        .object([
            "type": .string(type),
            "description": .string(description)
        ])
    }

    private nonisolated static func enumProp(_ values: [String], _ description: String) -> LCJSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(values.map { .string($0) }),
            "description": .string(description)
        ])
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
