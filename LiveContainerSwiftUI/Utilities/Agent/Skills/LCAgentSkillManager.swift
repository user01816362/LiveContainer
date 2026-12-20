//
//  LCAgentSkillManager.swift
//  LiveContainerSwiftUI
//
//  Implements the agentskills.io SKILL.md 3-tier progressive disclosure standard:
//  - Tier 1: Lean startup catalog (<available_skills>) with name, scope, and 1-line description.
//  - Tier 2: On-demand full SKILL.md instruction body + resource inventory (capped at 32 KB).
//  - Tier 3: Lazy resource reads inside scripts/, references/, assets/ with strict path guards.
//  Includes project (.agents/skills, .claude/skills) + global skill discovery and CRUD.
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

    // MARK: - Text Formatting Helpers

    nonisolated static func normalizeSkillLookupName(_ raw: String) -> String {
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
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
