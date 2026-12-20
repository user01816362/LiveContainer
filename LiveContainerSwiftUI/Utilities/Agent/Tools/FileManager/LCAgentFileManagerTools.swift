//
//  LCAgentFileManagerTools.swift
//  LiveContainerSwiftUI
//
//  Unified Filza-style file & archive manager tool (`lc_file_manager`) across
//  LiveContainer scopes (`documents`, `app_group`, `app_data`, `studio`, `modules`, `tmp`)
//  with strict component-by-component canonical containment, symlink escape rejection,
//  system-root/Applications/protected-file/signing-credential blocks, locked-app &
//  container-UUID guards, and automatic Modules/Studio store refresh.
//

import Foundation

enum LCAgentFileManagerTools {
    static let maxSHA256Bytes: Int64 = 128 * 1024 * 1024
    static let maxBase64WriteBytes = 4 * 1024 * 1024
    static let maxEditFileBytes = 4 * 1024 * 1024
    static let maxSearchContentBytes = 1 * 1024 * 1024
    static let maxSearchVisitedFiles = 4_000
    static let maxZipInputs = 64
    static let disabledSuffix = ".disabled"

    static let protectedRelativeRoots: Set<String> = [
        "applications",
        "data",
        "data/application",
        "data/appgroup",
        "modules",
        "studioprojects",
        "studiosdks",
        "agentdata",
        "dumps"
    ]

    static let protectedFileNames: Set<String> = [
        "lccontainerinfo.plist",
        "lcappinfo.plist",
        "moduleloader.dylib",
        "tweakloader.dylib",
        "moduleinfo.plist",
        "tweakinfo.plist"
    ]

    static let safeExtractOptions: LCArchiveExtractOptions = [
        .skipUnsafeLinks,
        .stripLeadingSlashes,
        .normalizePermissions
    ]

    enum ScopeKind: String, Sendable {
        case documents
        case appGroup = "app_group"
        case appData = "app_data"
        case studio
        case modules
        case tmp
    }

    struct ResolvedScope: Sendable {
        let kind: ScopeKind
        let rootURL: URL
        let label: String
        let studioProjectId: String?
        let stopAccess: @Sendable () -> Void
    }

    enum Resolution<T: Sendable>: Sendable {
        case success(T)
        case failure(LCAgentToolExecutionOutcome)
    }

    // MARK: - Tool Definition

    static let toolDefinition = LCAgentToolDefinition(
        name: "lc_file_manager",
        description: "Unified Filza-style file & archive manager across LiveContainer scopes ('documents', 'app_group', 'app_data', 'studio', 'modules', 'tmp'). Read-only actions: 'list', 'stat' (optional streaming sha256 <=128MB), 'search' (filename/content). Mutating actions: 'mkdir', 'write' (UTF-8 or base64 <=4MB, optional preserve_plist_format), 'edit' (exact search/replace with diff), 'rename', 'move', 'copy', 'delete' (confirm=true), 'zip', 'unzip'. Strictly enforces sandbox containment, blocks symlinks/signing credentials/system roots/Applications mutations/protected metadata, and enforces locked-app guards.",
        inputSchema: schema(
            properties: [
                "action": enumProp(
                    ["list", "stat", "search", "mkdir", "write", "edit", "rename", "move", "copy", "delete", "zip", "unzip"],
                    "File manager action to execute."
                ),
                "scope": enumProp(
                    ["documents", "app_group", "app_data", "studio", "modules", "tmp"],
                    "Source/target root scope (default 'documents')."
                ),
                "path": prop("string", "Relative path inside 'scope' (default '' for root on list/stat/search)."),
                "paths": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "description": .string("Array of relative source paths inside 'scope' for action='zip' (max 64).")
                ]),
                "bundle_id": prop("string", "Installed app bundle ID or folder name when scope='app_data'."),
                "name": prop("string", "Installed app display name fallback when scope='app_data'."),
                "container_folder_name": prop("string", "Optional data container folderName or display name when scope='app_data' (defaults to active container)."),
                "project_id": prop("string", "Studio project ID when scope='studio' (defaults to active project)."),
                "destination_scope": enumProp(
                    ["documents", "app_group", "app_data", "studio", "modules", "tmp"],
                    "Destination scope for 'move', 'copy', 'zip', or 'unzip' (defaults to 'scope')."
                ),
                "destination_path": prop("string", "Destination relative path inside 'destination_scope' for 'move', 'copy', 'zip', or 'unzip'."),
                "destination_bundle_id": prop("string", "Optional installed app bundle ID when destination_scope='app_data' (defaults to bundle_id)."),
                "destination_name": prop("string", "Optional installed app display name when destination_scope='app_data' (defaults to name)."),
                "destination_container_folder_name": prop("string", "Optional container folderName/name when destination_scope='app_data'."),
                "destination_project_id": prop("string", "Optional Studio project ID when destination_scope='studio' (defaults to project_id/active project)."),
                "recursive": prop("boolean", "Recurse subdirectories for action='list' (default false)."),
                "max_depth": prop("integer", "Maximum recursion depth for action='list' when recursive=true (default 3, max 12)."),
                "show_hidden": prop("boolean", "Include dot-prefixed hidden items for action='list' (default false)."),
                "sort_by": enumProp(["name", "size", "modified", "type"], "Sort order for action='list' (default 'name')."),
                "max_results": prop("integer", "Maximum results for 'list' (default 150, max 500) or 'search' (default 80, max 300)."),
                "sha256": prop("boolean", "Compute streaming SHA-256 digest in action='stat' for regular files <= 128 MB (default false)."),
                "query": prop("string", "Filename substring filter for action='search'."),
                "content_query": prop("string", "UTF-8 file content substring filter for action='search' (files <= 1 MB)."),
                "case_sensitive": prop("boolean", "Match case-sensitively in action='search' (default false)."),
                "content": prop("string", "UTF-8 text content for action='write'."),
                "base64_content": prop("string", "Base64-encoded binary content for action='write' (decoded size <= 4 MB)."),
                "preserve_plist_format": prop("boolean", "Parse XML plist and preserve existing binary/XML format in action='write' (default false)."),
                "overwrite": prop("boolean", "Allow overwriting an existing destination ('write' default true; 'move'/'copy'/'zip'/'unzip' default false and require confirm=true when target exists)."),
                "old_text": prop("string", "Exact existing text to replace for action='edit'."),
                "new_text": prop("string", "Replacement text for action='edit'."),
                "replace_all": prop("boolean", "Replace all occurrences in action='edit' (default false requires unique match)."),
                "new_name": prop("string", "New single-component filename/folder name for action='rename'."),
                "confirm": prop("boolean", "Required true for action='delete' and when overwriting existing targets in 'move', 'copy', 'zip', or 'unzip'.")
            ],
            required: ["action"]
        ),
        executionMode: .serialMutating,
        group: .core,
        deferLoading: false
    )

    // MARK: - Execution Dispatcher

    static func execute(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action'.")
        }

        switch action {
        case "list":
            return await executeList(args: args, activeProjectId: activeProjectId)
        case "stat":
            return await executeStat(args: args, activeProjectId: activeProjectId)
        case "search":
            return await executeSearch(args: args, activeProjectId: activeProjectId)
        case "mkdir":
            return await executeMkdir(args: args, activeProjectId: activeProjectId)
        case "write":
            return await executeWrite(args: args, activeProjectId: activeProjectId)
        case "edit":
            return await executeEdit(args: args, activeProjectId: activeProjectId)
        case "rename":
            return await executeRename(args: args, activeProjectId: activeProjectId)
        case "move":
            return await executeMoveOrCopy(args: args, activeProjectId: activeProjectId, isMove: true)
        case "copy":
            return await executeMoveOrCopy(args: args, activeProjectId: activeProjectId, isMove: false)
        case "delete":
            return await executeDelete(args: args, activeProjectId: activeProjectId)
        case "zip":
            return await executeZip(args: args, activeProjectId: activeProjectId)
        case "unzip":
            return await executeUnzip(args: args, activeProjectId: activeProjectId)
        default:
            return errorOutcome(
                "Invalid action '\(action)'. Allowed actions: list, stat, search, mkdir, write, edit, rename, move, copy, delete, zip, unzip."
            )
        }
    }

    // MARK: - Schema Helpers

    private static func schema(properties: [String: LCJSONValue], required: [String]) -> [String: LCJSONValue] {
        [
            "type": .string("object"),
            "properties": .object(properties),
            "required": .array(required.map(LCJSONValue.string))
        ]
    }

    private static func prop(_ type: String, _ description: String) -> LCJSONValue {
        .object([
            "type": .string(type),
            "description": .string(description)
        ])
    }

    private static func enumProp(_ values: [String], _ description: String) -> LCJSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(values.map(LCJSONValue.string)),
            "description": .string(description)
        ])
    }
}
