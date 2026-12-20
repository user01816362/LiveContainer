//
//  LCAgentSkillToolAdapter.swift
//  LiveContainerSwiftUI
//
//  Agent tool definition (`skills_manage`) and execution handler for LCAgentSkillManager.
//

import Foundation

extension LCAgentSkillManager {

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

    // MARK: - Tool Serialization & Schema Helpers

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
