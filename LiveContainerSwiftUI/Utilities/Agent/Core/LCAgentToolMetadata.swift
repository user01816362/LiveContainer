//
//  LCAgentToolMetadata.swift
//  LiveContainerSwiftUI
//
//  Central classification table mapping every LiveContainer Agent tool to its
//  execution concurrency mode (parallelReadOnly / serialMutating / interactive),
//  domain tool group, and deferred-loading policy.
//

import Foundation

enum LCAgentToolMetadata {
    struct Classification: Sendable {
        let executionMode: LCAgentToolExecutionMode
        let group: LCAgentToolGroup
        let deferLoading: Bool
    }

    private static let table: [String: Classification] = [
        // MARK: Core Tools (always loaded eagerly)
        "store_discover": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "store_decrypt": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "store_account_status": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "store_download": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "ask_user": Classification(executionMode: .interactive, group: .core, deferLoading: false),
        "read_tool_output": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "load_toolset": Classification(executionMode: .serialMutating, group: .core, deferLoading: false),
        "web_search": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "mcp_manage": Classification(executionMode: .serialMutating, group: .core, deferLoading: false),
        "mcp_list_resources": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "mcp_read_resource": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "agent_settings": Classification(executionMode: .serialMutating, group: .core, deferLoading: false),
        "network_inspect": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "lan_devices": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "generate_image": Classification(executionMode: .serialMutating, group: .core, deferLoading: false),
        "skills_manage": Classification(executionMode: .serialMutating, group: .core, deferLoading: false),
        "agent_memory": Classification(executionMode: .serialMutating, group: .core, deferLoading: false),
        "agent_sessions": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "subagent": Classification(executionMode: .serialMutating, group: .core, deferLoading: false),
        "lc_file_manager": Classification(executionMode: .serialMutating, group: .core, deferLoading: false),
        "list_installed_apps": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "app_get_details": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "app_list_files": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "app_read_file": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "dumps_list": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "dump_create_from_app": Classification(executionMode: .serialMutating, group: .core, deferLoading: false),
        "dump_summary": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "dump_search": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "dump_read_file": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "list_projects": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "list_files": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "read_file": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),
        "grep_files": Classification(executionMode: .parallelReadOnly, group: .core, deferLoading: false),

        // MARK: Binary Reverse Engineering & Forensics (15 tools — deferred)
        "dump_diff": Classification(executionMode: .parallelReadOnly, group: .binaryRE, deferLoading: true),
        "dump_write_note": Classification(executionMode: .serialMutating, group: .binaryRE, deferLoading: true),
        "dump_delete": Classification(executionMode: .serialMutating, group: .binaryRE, deferLoading: true),
        "dumps_manage": Classification(executionMode: .serialMutating, group: .binaryRE, deferLoading: true),
        "binary_inspect_macho": Classification(executionMode: .parallelReadOnly, group: .binaryRE, deferLoading: true),
        "binary_patch_macho": Classification(executionMode: .serialMutating, group: .binaryRE, deferLoading: true),
        "binary_disassemble_function": Classification(executionMode: .parallelReadOnly, group: .binaryRE, deferLoading: true),
        "binary_find_xrefs": Classification(executionMode: .parallelReadOnly, group: .binaryRE, deferLoading: true),
        "binary_assemble_arm64": Classification(executionMode: .parallelReadOnly, group: .binaryRE, deferLoading: true),
        "binary_security_triage": Classification(executionMode: .parallelReadOnly, group: .binaryRE, deferLoading: true),
        "crash_report_analyze": Classification(executionMode: .parallelReadOnly, group: .binaryRE, deferLoading: true),
        "bundle_resource_inspect": Classification(executionMode: .parallelReadOnly, group: .binaryRE, deferLoading: true),
        "ipa_repack_and_sign": Classification(executionMode: .serialMutating, group: .binaryRE, deferLoading: true),
        "patched_ipas_list": Classification(executionMode: .serialMutating, group: .binaryRE, deferLoading: true),
        "package_inspect": Classification(executionMode: .parallelReadOnly, group: .binaryRE, deferLoading: true),

        // MARK: Debug Studio & Live Runtime (10 tools — deferred)
        "open_app_debug_studio": Classification(executionMode: .serialMutating, group: .debugRuntime, deferLoading: true),
        "debug_status": Classification(executionMode: .parallelReadOnly, group: .debugRuntime, deferLoading: true),
        "debug_read_logs": Classification(executionMode: .parallelReadOnly, group: .debugRuntime, deferLoading: true),
        "debug_read_network": Classification(executionMode: .parallelReadOnly, group: .debugRuntime, deferLoading: true),
        "debug_capture_screenshot": Classification(executionMode: .parallelReadOnly, group: .debugRuntime, deferLoading: true),
        "debug_drive_ui": Classification(executionMode: .serialMutating, group: .debugRuntime, deferLoading: true),
        "debug_view_hierarchy": Classification(executionMode: .parallelReadOnly, group: .debugRuntime, deferLoading: true),
        "debug_read_tests": Classification(executionMode: .parallelReadOnly, group: .debugRuntime, deferLoading: true),
        "debug_inspect": Classification(executionMode: .serialMutating, group: .debugRuntime, deferLoading: true),
        "debug_script": Classification(executionMode: .serialMutating, group: .debugRuntime, deferLoading: true),

        // MARK: App Operations, Containers, Modules, Sources & Settings (21 tools — deferred)
        "app_update_settings": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "app_lifecycle_manage": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "run_app": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "list_running_apps": Classification(executionMode: .parallelReadOnly, group: .appOpsContainers, deferLoading: true),
        "control_running_app": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "install_ipa": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "uninstall_app": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "resign_app": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "app_list_containers": Classification(executionMode: .parallelReadOnly, group: .appOpsContainers, deferLoading: true),
        "app_manage_container": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "container_profile_manage": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "app_query_sqlite": Classification(executionMode: .parallelReadOnly, group: .appOpsContainers, deferLoading: true),
        "app_clear_cache": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "app_write_data_file": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "app_delete_data_file": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "modules_list": Classification(executionMode: .parallelReadOnly, group: .appOpsContainers, deferLoading: true),
        "module_manage": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "sources_manage": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "downloads_manage": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "livecontainer_settings": Classification(executionMode: .serialMutating, group: .appOpsContainers, deferLoading: true),
        "livecontainer_diagnostics": Classification(executionMode: .parallelReadOnly, group: .appOpsContainers, deferLoading: true),

        // MARK: Studio IDE, Build, Docs & Web (11 tools — deferred)
        "create_project": Classification(executionMode: .serialMutating, group: .studioIDE, deferLoading: true),
        "write_file": Classification(executionMode: .serialMutating, group: .studioIDE, deferLoading: true),
        "edit_file": Classification(executionMode: .serialMutating, group: .studioIDE, deferLoading: true),
        "delete_file": Classification(executionMode: .serialMutating, group: .studioIDE, deferLoading: true),
        "update_project_notes": Classification(executionMode: .serialMutating, group: .studioIDE, deferLoading: true),
        "studio_manage": Classification(executionMode: .serialMutating, group: .studioIDE, deferLoading: true),
        "sdk_manage": Classification(executionMode: .serialMutating, group: .studioIDE, deferLoading: true),
        "apple_docs_lookup": Classification(executionMode: .parallelReadOnly, group: .studioIDE, deferLoading: true),
        "web_fetch": Classification(executionMode: .parallelReadOnly, group: .studioIDE, deferLoading: true),
        "github_search": Classification(executionMode: .parallelReadOnly, group: .studioIDE, deferLoading: true),
        "download_file": Classification(executionMode: .serialMutating, group: .studioIDE, deferLoading: true),

        // MARK: Linux OS, Browser & GitHub CLI Workspace (5 tools — deferred)
        "linux_os_manage": Classification(executionMode: .serialMutating, group: .linuxCLI, deferLoading: true),
        "linux_exec": Classification(executionMode: .serialMutating, group: .linuxCLI, deferLoading: true),
        "linux_fs": Classification(executionMode: .serialMutating, group: .linuxCLI, deferLoading: true),
        "linux_browser": Classification(executionMode: .serialMutating, group: .linuxCLI, deferLoading: true),
        "github_manage": Classification(executionMode: .serialMutating, group: .linuxCLI, deferLoading: true),

        // MARK: SelfSigner Accounts, Signing, Refresh & Device Tools (2 tools — deferred)
        "account_manage": Classification(executionMode: .serialMutating, group: .selfSigner, deferLoading: true),
        "signer_manage": Classification(executionMode: .serialMutating, group: .selfSigner, deferLoading: true)
    ]

    /// Pure read-only action values on multi-action tools that are safe to execute concurrently.
    private static let readOnlyActionsByTool: [String: Set<String>] = [
        "mcp_manage": ["list", "get", "test", "list_tools"],
        "agent_settings": ["get", "list_models", "get_web_search"],
        "skills_manage": ["list", "read", "read_resource"],
        "agent_memory": ["list", "search", "read_markdown"],
        "lc_file_manager": ["list", "stat", "search"],
        "update_project_notes": ["read"],
        "sources_manage": ["list", "search", "updates", "versions"],
        "downloads_manage": ["list"],
        "livecontainer_settings": ["get", "sort_get"],
        "container_profile_manage": ["get", "audit", "telemetry", "list_catalog", "list_presets", "export_presets_json"],
        "studio_manage": [
            "get_settings",
            "toolchain_status",
            "toolchain_list_releases",
            "toolchain_verify",
            "remote_builder_script",
            "diagnostics"
        ],
        "sdk_manage": ["list", "search_online", "verify"],
        "dumps_manage": ["list_headers"],
        "binary_patch_macho": ["list_revisions"],
        "debug_script": ["list"],
        "linux_os_manage": ["list", "catalog", "status", "get_preferences", "list_themes"],
        "linux_fs": ["list", "read"],
        "linux_browser": ["list_tabs", "list_bookmarks", "list_history", "read_console", "read_network", "snapshot"],
        "github_manage": [
            "status",
            "list_repos",
            "list_prs",
            "list_issues",
            "list_workflows",
            "list_releases",
            "api_get"
        ],
        "account_manage": [
            "status",
            "list_accounts",
            "list_app_ids",
            "list_certificates",
            "diagnose",
            "get_config"
        ],
        "signer_manage": [
            "list_sideloaded",
            "refresh_status",
            "device_tools_status"
        ],
        "debug_inspect": [
            "ui_tree_rich",
            "object_inspect",
            "object_kvc",
            "heap_choose",
            "heap_snapshot",
            "heap_refs",
            "notifications_observers",
            "db_list",
            "db_query",
            "fs_list",
            "fs_read",
            "network_body",
            "events",
            "dylibs",
            "objc_search",
            "objc_inspect",
            "mempeek",
            "runtime_diag",
            "trace_read",
            "sandbox",
            "frida_info"
        ]
    ]

    static func classification(for toolName: String) -> Classification {
        table[toolName] ?? Classification(
            executionMode: .serialMutating,
            group: .core,
            deferLoading: false
        )
    }

    static func classify(tool: LCAgentToolDefinition) -> LCAgentToolDefinition {
        let info = classification(for: tool.name)
        return LCAgentToolDefinition(
            name: tool.name,
            description: tool.description,
            inputSchema: tool.inputSchema,
            executionMode: info.executionMode,
            group: info.group,
            deferLoading: info.deferLoading
        )
    }

    static func executionMode(for toolName: String) -> LCAgentToolExecutionMode {
        classification(for: toolName).executionMode
    }

    static func executionMode(for call: LCAgentToolCall) -> LCAgentToolExecutionMode {
        let base = classification(for: call.name).executionMode
        if base != .serialMutating {
            return base
        }
        if call.name == "patched_ipas_list" {
            let decodedArgs = call.decodedArguments()
            let deleteFilename = (decodedArgs?["delete_filename"]?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return deleteFilename.isEmpty ? .parallelReadOnly : .serialMutating
        }
        if call.name == "app_clear_cache" {
            let decodedArgs = call.decodedArguments()
            let scope = (decodedArgs?["scope"]?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return scope == "estimate" ? .parallelReadOnly : .serialMutating
        }
        guard let readActions = readOnlyActionsByTool[call.name] else {
            return .serialMutating
        }
        let decodedArgs = call.decodedArguments()
        let action = (decodedArgs?["action"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if action.isEmpty && call.name == "update_project_notes" {
            return .parallelReadOnly
        }
        if call.name == "linux_os_manage" && action == "manage_shortcuts" {
            let shortcutAction = (decodedArgs?["shortcut_action"]?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return (shortcutAction.isEmpty || shortcutAction == "list") ? .parallelReadOnly : .serialMutating
        }
        if call.name == "studio_manage" {
            if action == "cache_manage" {
                let cacheAction = (decodedArgs?["cache_action"]?.stringValue ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                return cacheAction == "status" ? .parallelReadOnly : .serialMutating
            }
            if action == "sdk_list" {
                return .parallelReadOnly
            }
        }
        return readActions.contains(action) ? .parallelReadOnly : .serialMutating
    }

    static func group(for toolName: String) -> LCAgentToolGroup {
        classification(for: toolName).group
    }
}
