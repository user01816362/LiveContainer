//
//  LCAgentLinuxTools.swift
//  LiveContainerSwiftUI
//
//  AI Agent tools for the Linux CLI Workspace & authenticated GitHub integration
//  (`linux_cli` toolset):
//  - `linux_os_manage`: Optional Linux OS distro catalog, container lifecycle
//    (create/install/start/stop/restart/delete), archive import/export, host
//    mount toggles, port forwarding, and opening the Linux CLI Workspace UI.
//  - `linux_exec`: Headless shell command execution inside the Linux OS
//    (auto-booting if stopped) with automatic secret scrubbing.
//  - `linux_fs`: Direct guest Linux OS filesystem operations (`list`, `read`,
//    `write`, `mkdir`, `rename`, `delete`).
//  - `github_manage`: Authenticated GitHub API/repo/PR/issue/workflow/release
//    management and auth/rate-limit/bridge status with automatic secret scrubbing.
//  - `linux_browser`: Native WKWebView browser tab control with localhost
//    loopback preview, DevTools console/network inspection, live JS evaluation,
//    and JPEG viewport snapshots.
//

import Foundation
import GhosttyTheme
import SwiptermKit

enum LCAgentLinuxTools {
    private static let maxExecOutputChars = 20_000
    private static let maxGuestReadBytes = 512 * 1024
    private static let defaultGuestReadBytes = 64 * 1024
    private static let maxGuestWriteBytes = 4 * 1024 * 1024
    private static let maxGitHubBodyChars = 24_000
    private static let defaultExecTimeoutSeconds: TimeInterval = 60
    private static let maxExecTimeoutSeconds: TimeInterval = 600

    // MARK: - Tool Definitions

    static let toolDefinitions: [LCAgentToolDefinition] = [
        linuxOSManageDefinition,
        linuxExecDefinition,
        linuxFSDefinition,
        githubManageDefinition,
        linuxBrowserDefinition
    ]

    private static let linuxOSManageDefinition = LCAgentToolDefinition(
        name: "linux_os_manage",
        description: "Manage LiveContainer's on-device Linux OS containers and Linux CLI Workspace: list installed systems, inspect the optional distro & preset catalog (Alpine & Debian recommended), inspect runtime/network/mount/GitHub-bridge status, create & install a Linux OS, update container settings (name, RAM, vCPU, default shell, active selection), start/stop/restart/delete containers, import/export OS archives, toggle host mounts (/mnt/projects, /mnt/shared, /mnt/dumps, /mnt/modules), manage port forwarding, inspect/update terminal preferences & Ghostty themes, manage quick command shortcuts, or open the Linux CLI Workspace UI.",
        inputSchema: schema(
            properties: [
                "action": enumProp(
                    [
                        "list",
                        "catalog",
                        "status",
                        "create",
                        "update_container",
                        "start",
                        "stop",
                        "restart",
                        "delete",
                        "import_archive",
                        "export_archive",
                        "mounts",
                        "ports",
                        "get_preferences",
                        "update_preferences",
                        "list_themes",
                        "manage_shortcuts",
                        "open_cli"
                    ],
                    "Linux OS management action to execute."
                ),
                "container_id": prop("string", "Target Linux container ID or name (defaults to active container)."),
                "name": prop("string", "Display name for 'create', 'import_archive', 'update_container', or 'manage_shortcuts' (add)."),
                "distro": enumProp(
                    [
                        "alpine",
                        "debian",
                        "ubuntu",
                        "arch",
                        "fedora",
                        "voidLinux",
                        "kali",
                        "nixos",
                        "customOCI",
                        "customArchive"
                    ],
                    "Linux distribution ID for 'create' or 'import_archive' (default 'alpine' for create, 'customArchive' for import_archive)."
                ),
                "oci_reference": prop("string", "Optional OCI image reference for 'create' (required when distro='customOCI'; defaults to the distro's built-in OCI image)."),
                "software_preset": enumProp(
                    ["minimal", "devGitHub", "fullPolyglot"],
                    "Optional first-boot software preset for 'create': 'minimal', 'devGitHub' (default: git, gh, python3, curl, jq, openssh), or 'fullPolyglot' (adds node, clang, cmake, build tools)."
                ),
                "memory_mb": prop("integer", "RAM limit in MB for 'create' or 'update_container' (default 1024, range 256-8192)."),
                "memory_limit_mb": prop("integer", "RAM limit in MB for 'update_container' or 'create' (range 256-8192; alias of memory_mb)."),
                "cpu_count": prop("integer", "vCPU count for 'create' or 'update_container' (default 2, range 1-8)."),
                "default_shell": prop("string", "Default guest shell absolute path for 'update_container' (e.g. '/bin/bash' or '/bin/sh')."),
                "select": prop("boolean", "Set the target container as the selected active container on 'update_container' (default false)."),
                "light_theme": prop("string", "Light Ghostty terminal theme name for 'update_preferences' (discover via action='list_themes')."),
                "dark_theme": prop("string", "Dark Ghostty terminal theme name for 'update_preferences' (discover via action='list_themes')."),
                "font_family": prop("string", "Monospace font family name for 'update_preferences' (e.g. 'SF Mono', 'Menlo', 'Courier New', 'System Monospace', or an imported font)."),
                "font_size": prop("number", "Terminal font size in points for 'update_preferences' (clamped 8-28)."),
                "confirm_multiline_paste": prop("boolean", "Enable or disable multiline paste confirmation guard for 'update_preferences'."),
                "show_accessory_bar": prop("boolean", "Show or hide the terminal accessory bar for 'update_preferences'."),
                "query": prop("string", "Optional search filter for 'list_themes'."),
                "appearance": enumProp(["all", "light", "dark"], "Optional theme brightness filter for 'list_themes' (default 'all')."),
                "limit": prop("integer", "Maximum themes to return for 'list_themes' (default 50, max 200)."),
                "shortcut_action": enumProp(
                    ["list", "add", "remove", "reset_defaults"],
                    "Sub-action for 'manage_shortcuts' (default 'list')."
                ),
                "shortcut_id": prop("string", "Shortcut ID (or name) for 'manage_shortcuts' ('remove' or optional ID for 'add')."),
                "shortcut_name": prop("string", "Shortcut display name for 'manage_shortcuts' ('add' or 'remove'; falls back to 'name')."),
                "system_image": prop("string", "Optional SF Symbol name for 'manage_shortcuts(shortcut_action: \"add\")' (default 'terminal')."),
                "path": prop("string", "Sandbox path (inside Documents/, StudioProjects/, AppGroup/, Modules/, LinuxShared/, or tmp/) to a rootfs/OCI tar archive for 'import_archive'."),
                "mount_id": prop("string", "Host mount ID (or guest_path/label) to toggle on 'mounts'."),
                "port": prop("integer", "Guest/host port number (1-65535) for 'ports'."),
                "protocol": enumProp(["tcp", "udp"], "Transport protocol for 'ports' (default 'tcp')."),
                "enabled": prop("boolean", "Enable or disable the specified mount ('mounts') or forwarded port ('ports')."),
                "tab": enumProp(["terminal", "browser", "files", "systems", "settings"], "Target Linux CLI Workspace tab for 'open_cli' (default 'terminal', or 'browser' when 'url' is provided)."),
                "working_directory": prop("string", "Optional guest working directory for 'open_cli' or 'manage_shortcuts(shortcut_action: \"add\")' (e.g. '/mnt/projects')."),
                "command": prop("string", "Optional command to queue in the terminal for 'open_cli', or command string for 'manage_shortcuts(shortcut_action: \"add\")'."),
                "url": prop("string", "Optional URL or search query to load in the Linux Browser tab for 'open_cli'."),
                "confirm": prop("boolean", "Must be true for destructive 'delete' action.")
            ],
            required: ["action"]
        )
    )

    private static let linuxExecDefinition = LCAgentToolDefinition(
        name: "linux_exec",
        description: "Execute a shell command headlessly inside a LiveContainer Linux OS container (supports git, gh, python3, node, clang, shell pipelines, etc.). Auto-boots the active or specified Linux OS if stopped (unless auto_boot=false) and scrubs all secrets (including GH_TOKEN) from stdout and stderr.",
        inputSchema: schema(
            properties: [
                "command": prop("string", "Shell command string to execute inside the Linux container."),
                "working_directory": prop("string", "Optional guest working directory (e.g. '/mnt/projects' or '/root')."),
                "timeout_seconds": prop("number", "Execution timeout in seconds (default 60, max 600)."),
                "container_id": prop("string", "Optional target Linux container ID or name (defaults to active container)."),
                "auto_boot": prop("boolean", "Automatically boot the target Linux OS if stopped (default true).")
            ],
            required: ["command"]
        )
    )

    private static let linuxFSDefinition = LCAgentToolDefinition(
        name: "linux_fs",
        description: "Inspect and modify files directly inside the guest Linux OS filesystem: list directories, read UTF-8/binary files (with secret scrubbing), write files with optional POSIX permissions, create directories, rename/move paths, and delete paths (confirm=true).",
        inputSchema: schema(
            properties: [
                "action": enumProp(
                    ["list", "read", "write", "mkdir", "rename", "delete"],
                    "Guest filesystem action to execute."
                ),
                "path": prop("string", "Absolute guest Linux path starting with '/' (required for read, write, mkdir, delete; defaults to '/' for list)."),
                "old_path": prop("string", "Source absolute guest Linux path for 'rename'."),
                "new_path": prop("string", "Destination absolute guest Linux path for 'rename'."),
                "content": prop("string", "File contents to write for 'write' (UTF-8 text, or base64 when is_base64=true)."),
                "is_base64": prop("boolean", "Interpret 'content' as base64-encoded bytes on 'write' (default false)."),
                "permissions": prop("string", "Optional POSIX octal permissions for 'write' (e.g. '0644' or '0755')."),
                "max_bytes": prop("integer", "Maximum bytes to read for 'read' (default 65536, max 524288)."),
                "container_id": prop("string", "Optional target Linux container ID or name (defaults to active container)."),
                "confirm": prop("boolean", "Must be true for destructive 'delete' action.")
            ],
            required: ["action"]
        )
    )

    private static let githubManageDefinition = LCAgentToolDefinition(
        name: "github_manage",
        description: "Manage authenticated GitHub account (PAT sign-in, sign-out, OAuth Device Flow Client ID), repositories, pull requests, issues, Actions workflows, releases, and read-only GitHub REST API queries via LiveContainer's Keychain-stored GitHub token. All outputs are automatically secret-scrubbed.",
        inputSchema: schema(
            properties: [
                "action": enumProp(
                    [
                        "status",
                        "set_token",
                        "sign_out",
                        "set_oauth_client_id",
                        "list_repos",
                        "create_repo",
                        "list_prs",
                        "create_pr",
                        "list_issues",
                        "create_issue",
                        "list_workflows",
                        "dispatch_workflow",
                        "list_releases",
                        "api_get"
                    ],
                    "GitHub management action to execute."
                ),
                "token": prop("string", "GitHub Personal Access Token for 'set_token' (verified against GitHub, saved in Keychain, and synced to Linux CLI; never echoed back)."),
                "client_id": prop("string", "GitHub OAuth App Client ID for 'set_oauth_client_id' (pass empty string to clear)."),
                "owner": prop("string", "Repository owner or organization (optional if repo uses 'owner/repo' shorthand)."),
                "repo": prop("string", "Repository name, or 'owner/repo' shorthand."),
                "name": prop("string", "Repository name for 'create_repo'."),
                "description": prop("string", "Optional repository description for 'create_repo'."),
                "private": prop("boolean", "Whether to create a private repository on 'create_repo' (default true)."),
                "state": enumProp(["open", "closed", "all"], "Filter state for 'list_prs' or 'list_issues' (default 'open')."),
                "title": prop("string", "Title for 'create_pr' or 'create_issue'."),
                "body": prop("string", "Markdown body/description for 'create_pr' or 'create_issue'."),
                "head": prop("string", "Head branch name (or 'user:branch') for 'create_pr'."),
                "base": prop("string", "Base target branch for 'create_pr' (default 'main')."),
                "draft": prop("boolean", "Create as a draft pull request on 'create_pr' (default false)."),
                "labels": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "description": .string("Optional label names for 'create_issue'.")
                ]),
                "workflow_id": prop("string", "Workflow numeric ID or filename (e.g. 'ci.yml') for 'dispatch_workflow'."),
                "ref": prop("string", "Git branch or tag ref (e.g. 'main') for 'dispatch_workflow'."),
                "inputs": .object([
                    "type": .string("object"),
                    "description": .string("Optional workflow_dispatch input key-value pairs for 'dispatch_workflow'.")
                ]),
                "path": prop("string", "GitHub REST API path starting with '/' for read-only 'api_get' (e.g. '/user/orgs' or '/repos/owner/repo/branches')."),
                "sort": enumProp(["updated", "created", "pushed", "full_name"], "Sort order for 'list_repos' (default 'updated')."),
                "limit": prop("integer", "Maximum items to return for list actions (default 20, max 100)."),
                "confirm": prop("boolean", "Must be true for mutating/destructive actions 'create_repo', 'create_pr', 'dispatch_workflow', and 'sign_out'.")
            ],
            required: ["action"]
        )
    )

    private static let linuxBrowserDefinition = LCAgentToolDefinition(
        name: "linux_browser",
        description: "Control LiveContainer's native Linux Workspace WKWebView Browser tab: navigate/reload/stop/back/forward, switch mobile/desktop User-Agent, manage bookmarks & browsing history, list open tabs and forwarded ports, read captured JavaScript console logs (log/info/warn/error/debug) and network requests (fetch/XHR), evaluate JavaScript expressions live against the page, capture JPEG viewport snapshots for visual inspection, and close tabs.",
        inputSchema: schema(
            properties: [
                "action": enumProp(
                    [
                        "navigate",
                        "reload",
                        "stop",
                        "back",
                        "forward",
                        "set_user_agent",
                        "list_tabs",
                        "list_bookmarks",
                        "add_bookmark",
                        "remove_bookmark",
                        "list_history",
                        "clear_history",
                        "read_console",
                        "read_network",
                        "eval_js",
                        "snapshot",
                        "close_tab"
                    ],
                    "Browser action to execute."
                ),
                "url": prop("string", "Target URL (e.g. 'http://127.0.0.1:3000', 'localhost:5173', 'https://example.com') or Google search query for 'navigate', bookmark URL for 'add_bookmark', or URL match for 'remove_bookmark'."),
                "title": prop("string", "Optional bookmark title for 'add_bookmark'."),
                "id": prop("string", "Bookmark UUID for 'remove_bookmark' (alias of bookmark_id)."),
                "bookmark_id": prop("string", "Bookmark UUID for 'remove_bookmark'."),
                "mode": enumProp(["mobile", "desktop"], "User-Agent mode for 'set_user_agent'."),
                "new_tab": prop("boolean", "Open 'url' in a new browser tab on 'navigate' (default false)."),
                "open_ui": prop("boolean", "Present the Linux Workspace Hub on the Browser tab on 'navigate' (default false)."),
                "tab_id": prop("string", "Optional target browser tab UUID (defaults to the active tab)."),
                "level": enumProp(
                    ["all", "log", "info", "warn", "error", "debug"],
                    "Optional console log level filter for 'read_console' (default 'all')."
                ),
                "limit": prop("integer", "Maximum entries to return for 'read_console' (default 50, max 300), 'read_network' (default 50, max 200), or 'list_history' (default 30, max 100)."),
                "script": prop("string", "JavaScript expression or script to evaluate against the page for 'eval_js'.")
            ],
            required: ["action"]
        )
    )

    // MARK: - Execution Dispatcher

    static func execute(
        toolCall: LCAgentToolCall,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> LCAgentToolExecutionOutcome? {
        let args = toolCall.decodedArguments() ?? [:]

        switch toolCall.name {
        case "linux_os_manage":
            return await executeLinuxOSManage(args: args, progressHandler: progressHandler)
        case "linux_exec":
            return await executeLinuxExec(args: args, progressHandler: progressHandler)
        case "linux_fs":
            return await executeLinuxFS(args: args, progressHandler: progressHandler)
        case "github_manage":
            return await executeGitHubManage(args: args, progressHandler: progressHandler)
        case "linux_browser":
            return await executeLinuxBrowser(args: args, progressHandler: progressHandler)
        default:
            return nil
        }
    }

    // MARK: - 1. linux_os_manage

    @MainActor
    private static func executeLinuxOSManage(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action'.")
        }

        let manager = LCLinuxWorkspaceManager.shared
        manager.ensureLoaded()

        switch action {
        case "list":
            return formatContainerList(manager: manager)

        case "catalog":
            return formatCatalog()

        case "status":
            return formatWorkspaceStatus(manager: manager)

        case "create":
            return await executeCreateOS(args: args, manager: manager, progressHandler: progressHandler)

        case "start":
            guard let target = resolveContainer(args: args, manager: manager) else {
                return errorOutcome(noContainerGuidance(args: args, manager: manager))
            }
            progressHandler?("Starting Linux OS…", target.name)
            do {
                try await manager.startOS(containerId: target.id)
                return scrubbedOutcome(
                    """
                    Started Linux OS '\(target.name)':
                    - container_id: \(target.id)
                    - distro: \(target.distro.displayName) (\(target.distro.rawValue))
                    - runtime_state: \(manager.runtimeState.statusText)
                    - is_running: \(manager.isRunning)
                    - network_status: \(formatNetworkStatus(manager.networkStatus))
                    """
                )
            } catch {
                return errorOutcome("Failed to start Linux OS '\(target.name)': \(error.localizedDescription)")
            }

        case "stop":
            progressHandler?("Stopping Linux OS…", manager.activeContainer?.name ?? "Active OS")
            await manager.stopOS()
            return scrubbedOutcome(
                """
                Stopped Linux OS.
                - runtime_state: \(manager.runtimeState.statusText)
                - is_running: \(manager.isRunning)
                """
            )

        case "restart":
            progressHandler?("Restarting Linux OS…", manager.activeContainer?.name ?? "Active OS")
            do {
                try await manager.restartOS()
                return scrubbedOutcome(
                    """
                    Restarted Linux OS.
                    - active_container: \(manager.activeContainer?.name ?? "(none)")
                    - runtime_state: \(manager.runtimeState.statusText)
                    - is_running: \(manager.isRunning)
                    """
                )
            } catch {
                return errorOutcome("Failed to restart Linux OS: \(error.localizedDescription)")
            }

        case "delete":
            guard args["confirm"]?.boolValue == true else {
                return errorOutcome("Deleting a Linux OS container is destructive and requires explicit confirm=true.")
            }
            guard let target = resolveContainer(args: args, manager: manager) else {
                return errorOutcome(noContainerGuidance(args: args, manager: manager))
            }
            progressHandler?("Deleting Linux OS…", target.name)
            do {
                try await manager.deleteOS(containerId: target.id)
                return scrubbedOutcome(
                    """
                    Deleted Linux OS '\(target.name)' (\(target.id)).
                    - remaining_containers: \(manager.containers.count)
                    """
                )
            } catch {
                return errorOutcome("Failed to delete Linux OS '\(target.name)': \(error.localizedDescription)")
            }

        case "import_archive":
            let rawPath = trimmedArg(args, "path")
            guard !rawPath.isEmpty else {
                return errorOutcome("Missing required parameter 'path' for linux_os_manage(action: 'import_archive').")
            }
            let resolvedURL: URL
            switch resolveAllowedLocalPath(rawPath) {
            case .success(let url):
                resolvedURL = url
            case .failure(let err):
                return err
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir), !isDir.boolValue else {
                return errorOutcome("Archive file not found (or is a directory) at '\(rawPath)'.")
            }

            let distroRaw = trimmedArg(args, "distro")
            let distro: LCLinuxDistroID
            if distroRaw.isEmpty {
                distro = .customArchive
            } else if let parsed = parseDistroID(distroRaw) {
                distro = parsed
            } else {
                return errorOutcome("Invalid distro '\(distroRaw)'. Allowed: \(LCLinuxDistroID.allCases.map(\.rawValue).joined(separator: ", ")).")
            }

            let explicitName = trimmedArg(args, "name")
            let fallbackName = resolvedURL.deletingPathExtension().lastPathComponent
            let resolvedName = explicitName.isEmpty ? (fallbackName.isEmpty ? "Imported Linux" : fallbackName) : explicitName

            progressHandler?("Importing Linux Archive…", resolvedName)
            do {
                let created = try await manager.importOSArchive(
                    from: resolvedURL,
                    name: resolvedName,
                    distro: distro
                )
                return scrubbedOutcome(
                    """
                    Imported Linux OS archive successfully:
                    - container_id: \(created.id)
                    - name: \(created.name)
                    - distro: \(created.distro.displayName) (\(created.distro.rawValue))
                    - source_path: \(resolvedURL.path)
                    - disk_size: \(formatBytes(created.diskBytes))
                    - installed: \(created.isInstalled)
                    """
                )
            } catch {
                return errorOutcome("Failed to import Linux OS archive: \(error.localizedDescription)")
            }

        case "export_archive":
            guard let target = resolveContainer(args: args, manager: manager) else {
                return errorOutcome(noContainerGuidance(args: args, manager: manager))
            }
            progressHandler?("Exporting Linux Archive…", target.name)
            do {
                let archiveURL = try await manager.exportOSArchive(containerId: target.id)
                let attrs = try? FileManager.default.attributesOfItem(atPath: archiveURL.path)
                let sizeBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                return scrubbedOutcome(
                    """
                    Exported Linux OS '\(target.name)' to archive:
                    - container_id: \(target.id)
                    - archive_path: \(archiveURL.path)
                    - size: \(formatBytes(sizeBytes)) (\(sizeBytes) bytes)
                    """
                )
            } catch {
                return errorOutcome("Failed to export Linux OS '\(target.name)': \(error.localizedDescription)")
            }

        case "mounts":
            guard let target = resolveContainer(args: args, manager: manager) else {
                return errorOutcome(noContainerGuidance(args: args, manager: manager))
            }
            let mountQuery = trimmedArg(args, "mount_id")
            if !mountQuery.isEmpty {
                guard let enabled = args["enabled"]?.boolValue else {
                    return errorOutcome("When specifying 'mount_id' on linux_os_manage(action: 'mounts'), you must also pass enabled=true or enabled=false.")
                }
                let matchedMount = target.hostMounts.first { mount in
                    mount.id == mountQuery
                        || mount.guestPath == mountQuery
                        || mount.label.caseInsensitiveCompare(mountQuery) == .orderedSame
                }
                let resolvedMountId = matchedMount?.id ?? mountQuery
                do {
                    try await manager.toggleMount(containerId: target.id, mountId: resolvedMountId, enabled: enabled)
                } catch {
                    return errorOutcome("Failed to toggle mount '\(resolvedMountId)': \(error.localizedDescription)")
                }
            }

            let refreshed = manager.containers.first(where: { $0.id == target.id }) ?? target
            var lines: [String] = [
                "Host Mounts for '\(refreshed.name)' (\(refreshed.id)):"
            ]
            if refreshed.hostMounts.isEmpty {
                lines.append("(no host mounts configured)")
            } else {
                for mount in refreshed.hostMounts {
                    let status = mount.enabled ? "enabled" : "disabled"
                    let mode = mount.readOnly ? "ro" : "rw"
                    lines.append("- [\(status)] \(mount.label) (id=\(mount.id)) | guest=\(mount.guestPath) <- host=\(mount.hostPath) [\(mode)]")
                }
            }
            return scrubbedOutcome(lines.joined(separator: "\n"))

        case "ports":
            if let portInt = args["port"]?.intValue {
                guard (1...65535).contains(portInt) else {
                    return errorOutcome("Invalid port \(portInt). Port must be between 1 and 65535.")
                }
                let protoRaw = trimmedArg(args, "protocol").lowercased()
                let proto = protoRaw.isEmpty ? "tcp" : protoRaw
                guard proto == "tcp" || proto == "udp" else {
                    return errorOutcome("Invalid protocol '\(protoRaw)'. Allowed: 'tcp', 'udp'.")
                }
                let enabled = args["enabled"]?.boolValue ?? true
                let transportProto: LinuxPort.TransportProtocol = proto == "udp" ? .udp : .tcp
                do {
                    try manager.setPortForwarding(
                        port: UInt16(portInt),
                        proto: transportProto,
                        enabled: enabled
                    )
                } catch {
                    return errorOutcome("Failed to update port forwarding for \(proto)/\(portInt): \(error.localizedDescription)")
                }
            }

            var lines: [String] = [
                "Linux Port Forwarding:",
                "- is_running: \(manager.isRunning)",
                "- network_status: \(formatNetworkStatus(manager.networkStatus))",
                "- forwarded_ports (\(manager.forwardedPorts.count)):"
            ]
            if manager.forwardedPorts.isEmpty {
                lines.append("  (none)")
            } else {
                for entry in manager.forwardedPorts {
                    lines.append("  • \(entry.transportProtocol.rawValue)/\(entry.number)")
                }
            }
            return scrubbedOutcome(lines.joined(separator: "\n"))

        case "get_preferences":
            return formatLinuxPreferences(manager: manager)

        case "update_preferences":
            return executeUpdateLinuxPreferences(args: args, manager: manager)

        case "list_themes":
            return executeListLinuxThemes(args: args, manager: manager)

        case "manage_shortcuts":
            return executeManageLinuxShortcuts(args: args, manager: manager)

        case "update_container":
            return executeUpdateLinuxContainer(args: args, manager: manager)

        case "open_cli":
            let tabRaw = trimmedArg(args, "tab").lowercased()
            let tab: LCLinuxTab
            if tabRaw.isEmpty {
                tab = .terminal
            } else if let parsed = LCLinuxTab(rawValue: tabRaw) {
                tab = parsed
            } else {
                return errorOutcome("Invalid tab '\(tabRaw)'. Allowed: terminal, browser, files, systems, settings.")
            }
            let workingDirectory = nonEmptyArg(args, "working_directory")
            let command = nonEmptyArg(args, "command")
            let browserURL = nonEmptyArg(args, "url")
            DataManager.shared.model.openLinuxWorkspace(
                tab: tab,
                workingDirectory: workingDirectory,
                command: command,
                url: browserURL
            )
            let effectiveTab: LCLinuxTab = (tab == .terminal && browserURL != nil && command == nil) ? .browser : tab
            var lines: [String] = [
                "Opened Linux CLI Workspace:",
                "- tab: \(effectiveTab.rawValue)"
            ]
            if let workingDirectory {
                lines.append("- working_directory: \(workingDirectory)")
            }
            if let command {
                lines.append("- queued_command: \(LCAgentKeychain.scrubSecrets(from: command))")
            }
            if let browserURL {
                lines.append("- url: \(LCAgentKeychain.scrubSecrets(from: browserURL))")
            }
            return scrubbedOutcome(lines.joined(separator: "\n"))

        default:
            return errorOutcome("Unknown linux_os_manage action '\(action)'. Allowed: list, catalog, status, create, update_container, start, stop, restart, delete, import_archive, export_archive, mounts, ports, get_preferences, update_preferences, list_themes, manage_shortcuts, open_cli.")
        }
    }

    @MainActor
    private static func formatLinuxPreferences(manager: LCLinuxWorkspaceManager) -> LCAgentToolExecutionOutcome {
        let prefs = manager.preferences
        var lines: [String] = [
            "Linux Terminal & Workspace Preferences:",
            "- light_theme: \(prefs.lightThemeName)",
            "- dark_theme: \(prefs.darkThemeName)",
            "- font_family: \(prefs.fontFamily)",
            "- font_size: \(String(format: "%.1f", prefs.fontSize)) pt",
            "- confirm_multiline_paste: \(prefs.confirmMultilinePaste)",
            "- show_accessory_bar: \(prefs.showAccessoryBar)",
            "- selected_container_id: \(manager.selectedContainerId ?? "(none)")"
        ]
        if !manager.customFontFamilies.isEmpty {
            lines.append("- custom_font_families: \(manager.customFontFamilies.joined(separator: ", "))")
        }
        lines.append("- shortcuts (\(prefs.shortcuts.count)):")
        if prefs.shortcuts.isEmpty {
            lines.append("  (none)")
        } else {
            for sc in prefs.shortcuts {
                lines.append("  • \(sc.name) (id=\(sc.id), icon=\(sc.systemImage), cwd=\(sc.workingDirectory)) -> \(sc.command)")
            }
        }
        return scrubbedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func executeUpdateLinuxPreferences(
        args: [String: LCJSONValue],
        manager: LCLinuxWorkspaceManager
    ) -> LCAgentToolExecutionOutcome {
        var updated = manager.preferences
        var changedFields: [String] = []

        if let rawLight = nonEmptyArg(args, "light_theme") {
            guard let resolved = resolveGhosttyThemeName(rawLight) else {
                return errorOutcome("Unknown light_theme '\(rawLight)'. Use linux_os_manage(action: 'list_themes', query: '\(rawLight)') to discover valid Ghostty themes.")
            }
            updated.lightThemeName = resolved
            changedFields.append("light_theme=\(resolved)")
        }

        if let rawDark = nonEmptyArg(args, "dark_theme") {
            guard let resolved = resolveGhosttyThemeName(rawDark) else {
                return errorOutcome("Unknown dark_theme '\(rawDark)'. Use linux_os_manage(action: 'list_themes', query: '\(rawDark)') to discover valid Ghostty themes.")
            }
            updated.darkThemeName = resolved
            changedFields.append("dark_theme=\(resolved)")
        }

        if let fontFamily = nonEmptyArg(args, "font_family") {
            updated.fontFamily = fontFamily
            changedFields.append("font_family=\(fontFamily)")
        }

        if let rawSize = args["font_size"]?.doubleValue ?? args["font_size"]?.intValue.map(Double.init) {
            let clamped = min(max(8.0, rawSize), 28.0)
            updated.fontSize = clamped
            changedFields.append("font_size=\(String(format: "%.1f", clamped))")
        }

        if let confirmPaste = args["confirm_multiline_paste"]?.boolValue {
            updated.confirmMultilinePaste = confirmPaste
            changedFields.append("confirm_multiline_paste=\(confirmPaste)")
        }

        if let showAccessory = args["show_accessory_bar"]?.boolValue {
            updated.showAccessoryBar = showAccessory
            changedFields.append("show_accessory_bar=\(showAccessory)")
        }

        guard !changedFields.isEmpty else {
            return errorOutcome("No preference fields provided for linux_os_manage(action: 'update_preferences'). Supply any of: light_theme, dark_theme, font_family, font_size (8-28), confirm_multiline_paste, show_accessory_bar.")
        }

        manager.preferences = updated
        manager.savePreferences()

        var lines: [String] = [
            "Updated Linux terminal preferences (\(changedFields.joined(separator: ", "))):",
            "- light_theme: \(manager.preferences.lightThemeName)",
            "- dark_theme: \(manager.preferences.darkThemeName)",
            "- font_family: \(manager.preferences.fontFamily)",
            "- font_size: \(String(format: "%.1f", manager.preferences.fontSize)) pt",
            "- confirm_multiline_paste: \(manager.preferences.confirmMultilinePaste)",
            "- show_accessory_bar: \(manager.preferences.showAccessoryBar)"
        ]
        if let err = manager.lastError, !err.isEmpty {
            lines.append("- warning: \(err)")
        }
        return scrubbedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func executeListLinuxThemes(
        args: [String: LCJSONValue],
        manager: LCLinuxWorkspaceManager
    ) -> LCAgentToolExecutionOutcome {
        let query = trimmedArg(args, "query")
        let appearanceRaw = trimmedArg(args, "appearance").lowercased()
        let appearance = appearanceRaw.isEmpty ? "all" : appearanceRaw
        guard ["all", "light", "dark"].contains(appearance) else {
            return errorOutcome("Invalid appearance '\(appearanceRaw)'. Allowed: all, light, dark.")
        }
        let limit = min(max(1, args["limit"]?.intValue ?? 50), 200)

        let baseThemes = query.isEmpty
            ? GhosttyThemeCatalog.allThemes
            : GhosttyThemeCatalog.search(query)

        let filtered = baseThemes.filter { theme in
            switch appearance {
            case "light": return !theme.isDark
            case "dark": return theme.isDark
            default: return true
            }
        }

        let slice = Array(filtered.prefix(limit))
        var lines: [String] = [
            "Ghostty Terminal Themes (showing \(slice.count) of \(filtered.count) matching; total catalog: \(GhosttyThemeCatalog.allThemes.count)):",
            "- current_light_theme: \(manager.preferences.lightThemeName)",
            "- current_dark_theme: \(manager.preferences.darkThemeName)"
        ]
        if !query.isEmpty {
            lines.append("- query: '\(query)'")
        }
        if appearance != "all" {
            lines.append("- appearance: \(appearance)")
        }
        lines.append("")
        if slice.isEmpty {
            lines.append("(no matching themes)")
        } else {
            for theme in slice {
                let kind = theme.isDark ? "dark" : "light"
                lines.append("- \(theme.name) [\(kind)] (bg=\(theme.background), fg=\(theme.foreground))")
            }
            if filtered.count > slice.count {
                lines.append("… (\(filtered.count - slice.count) more theme(s); pass a narrower 'query' or higher 'limit' up to 200)")
            }
        }
        return scrubbedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func executeManageLinuxShortcuts(
        args: [String: LCJSONValue],
        manager: LCLinuxWorkspaceManager
    ) -> LCAgentToolExecutionOutcome {
        let subActionRaw = trimmedArg(args, "shortcut_action").lowercased()
        let subAction = subActionRaw.isEmpty ? "list" : subActionRaw

        switch subAction {
        case "list":
            let shortcuts = manager.preferences.shortcuts
            var lines: [String] = ["Linux Terminal Command Shortcuts (\(shortcuts.count)):"]
            if shortcuts.isEmpty {
                lines.append("(none)")
            } else {
                for sc in shortcuts {
                    lines.append("- \(sc.name) (id=\(sc.id), icon=\(sc.systemImage), cwd=\(sc.workingDirectory))")
                    lines.append("  command: \(sc.command)")
                }
            }
            return scrubbedOutcome(lines.joined(separator: "\n"))

        case "add":
            let name = nonEmptyArg(args, "shortcut_name") ?? nonEmptyArg(args, "name") ?? ""
            let command = trimmedArg(args, "command")
            guard !name.isEmpty else {
                return errorOutcome("Missing required parameter 'shortcut_name' (or 'name') for manage_shortcuts(shortcut_action: 'add').")
            }
            guard !command.isEmpty else {
                return errorOutcome("Missing required parameter 'command' for manage_shortcuts(shortcut_action: 'add').")
            }
            let workingDir = nonEmptyArg(args, "working_directory") ?? "/root"
            let icon = nonEmptyArg(args, "system_image") ?? "terminal"
            let shortcutId = nonEmptyArg(args, "shortcut_id") ?? UUID().uuidString

            let shortcut = LCLinuxCommandShortcut(
                id: shortcutId,
                name: name,
                systemImage: icon,
                workingDirectory: workingDir,
                command: command
            )
            if let existingIdx = manager.preferences.shortcuts.firstIndex(where: { $0.id == shortcutId }) {
                manager.preferences.shortcuts[existingIdx] = shortcut
            } else {
                manager.preferences.shortcuts.append(shortcut)
            }
            manager.savePreferences()
            return scrubbedOutcome(
                """
                Saved Linux command shortcut '\(shortcut.name)':
                - id: \(shortcut.id)
                - system_image: \(shortcut.systemImage)
                - working_directory: \(shortcut.workingDirectory)
                - command: \(shortcut.command)
                - total_shortcuts: \(manager.preferences.shortcuts.count)
                """
            )

        case "remove":
            let query = nonEmptyArg(args, "shortcut_id")
                ?? nonEmptyArg(args, "shortcut_name")
                ?? nonEmptyArg(args, "name")
                ?? ""
            guard !query.isEmpty else {
                return errorOutcome("Missing required parameter 'shortcut_id' (or 'shortcut_name'/'name') for manage_shortcuts(shortcut_action: 'remove').")
            }
            let idx = manager.preferences.shortcuts.firstIndex(where: { $0.id == query })
                ?? manager.preferences.shortcuts.firstIndex(where: { $0.name.caseInsensitiveCompare(query) == .orderedSame })
            guard let matchedIndex = idx else {
                let available = manager.preferences.shortcuts.map { "\($0.name) (\($0.id))" }.joined(separator: ", ")
                return errorOutcome("Shortcut '\(query)' not found. Existing shortcuts: \(available.isEmpty ? "(none)" : available).")
            }
            let removed = manager.preferences.shortcuts.remove(at: matchedIndex)
            manager.savePreferences()
            return scrubbedOutcome(
                """
                Removed Linux command shortcut '\(removed.name)' (\(removed.id)).
                - remaining_shortcuts: \(manager.preferences.shortcuts.count)
                """
            )

        case "reset_defaults":
            manager.preferences.shortcuts = LCLinuxCommandShortcut.defaults
            manager.savePreferences()
            var lines: [String] = [
                "Reset Linux command shortcuts to defaults (\(manager.preferences.shortcuts.count)):"
            ]
            for sc in manager.preferences.shortcuts {
                lines.append("- \(sc.name) (id=\(sc.id), cwd=\(sc.workingDirectory)) -> \(sc.command)")
            }
            return scrubbedOutcome(lines.joined(separator: "\n"))

        default:
            return errorOutcome("Invalid shortcut_action '\(subActionRaw)'. Allowed: list, add, remove, reset_defaults.")
        }
    }

    @MainActor
    private static func executeUpdateLinuxContainer(
        args: [String: LCJSONValue],
        manager: LCLinuxWorkspaceManager
    ) -> LCAgentToolExecutionOutcome {
        guard let target = resolveContainer(args: args, manager: manager) else {
            return errorOutcome(noContainerGuidance(args: args, manager: manager))
        }

        var updated = target
        var changedConfig = false
        var changes: [String] = []

        if let newName = nonEmptyArg(args, "name") {
            updated.name = newName
            changedConfig = true
            changes.append("name='\(newName)'")
        }

        if let rawMemory = args["memory_limit_mb"]?.intValue ?? args["memory_mb"]?.intValue {
            let clampedMem = min(max(256, rawMemory), 8192)
            updated.memoryLimitMB = clampedMem
            changedConfig = true
            changes.append("memory_limit_mb=\(clampedMem)")
        }

        if let rawCPU = args["cpu_count"]?.intValue {
            let clampedCPU = min(max(1, rawCPU), 8)
            updated.cpuCount = clampedCPU
            changedConfig = true
            changes.append("cpu_count=\(clampedCPU)")
        }

        if let shell = nonEmptyArg(args, "default_shell") {
            guard isValidGuestPath(shell) else {
                return errorOutcome("Invalid default_shell '\(shell)'. Must be an absolute guest path starting with '/' (e.g. '/bin/bash' or '/bin/sh').")
            }
            updated.defaultShell = shell
            changedConfig = true
            changes.append("default_shell='\(shell)'")
        }

        let selectContainer = args["select"]?.boolValue == true
        if selectContainer {
            changes.append("selected=true")
        }

        guard changedConfig || selectContainer else {
            return errorOutcome("No updatable fields provided for linux_os_manage(action: 'update_container'). Supply any of: name, memory_limit_mb (or memory_mb), cpu_count, default_shell, select.")
        }

        if changedConfig {
            do {
                try manager.updateContainerConfig(updated)
            } catch {
                return errorOutcome("Failed to update Linux container '\(target.name)': \(error.localizedDescription)")
            }
        }
        if selectContainer {
            manager.selectedContainerId = target.id
        }

        let refreshed = manager.containers.first(where: { $0.id == target.id }) ?? updated
        var lines: [String] = [
            "Updated Linux OS container '\(refreshed.name)' (\(changes.joined(separator: ", "))):",
            "- container_id: \(refreshed.id)",
            "- name: \(refreshed.name)",
            "- distro: \(refreshed.distro.displayName) (\(refreshed.distro.rawValue))",
            "- memory_limit_mb: \(refreshed.memoryLimitMB)",
            "- cpu_count: \(refreshed.cpuCount)",
            "- default_shell: \(refreshed.defaultShell)",
            "- selected: \(manager.selectedContainerId == refreshed.id)"
        ]
        if case .running(let runningId) = manager.runtimeState, runningId == refreshed.id, changedConfig {
            lines.append("- note: Container is currently running; resource limit changes take effect on next restart and default_shell applies to new terminal sessions.")
        }
        return scrubbedOutcome(lines.joined(separator: "\n"))
    }

    private static func resolveGhosttyThemeName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let exact = GhosttyThemeCatalog.theme(named: trimmed) {
            return exact.name
        }
        if let ci = GhosttyThemeCatalog.allThemes.first(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return ci.name
        }
        return nil
    }

    @MainActor
    private static func formatContainerList(manager: LCLinuxWorkspaceManager) -> LCAgentToolExecutionOutcome {
        let activeId = manager.activeContainer?.id
        var lines: [String] = [
            "Linux OS Containers (\(manager.containers.count)):",
            "- runtime_state: \(manager.runtimeState.statusText)",
            "- is_running: \(manager.isRunning)",
            "- network_status: \(formatNetworkStatus(manager.networkStatus))"
        ]
        if manager.containers.isEmpty {
            lines.append("")
            lines.append("No Linux OS installed yet. All Linux distros are optional on-demand downloads.")
            lines.append("Use linux_os_manage(action: 'catalog') to browse recommended distros (Alpine & Debian) or linux_os_manage(action: 'create', distro: 'alpine') to install one.")
            return scrubbedOutcome(lines.joined(separator: "\n"))
        }

        lines.append("")
        for container in manager.containers {
            var badges: [String] = []
            if container.id == activeId { badges.append("active") }
            if case .running(let runningId) = manager.runtimeState, runningId == container.id {
                badges.append("running")
            }
            if !container.isInstalled { badges.append("not_installed") }
            let badgeText = badges.isEmpty ? "" : " [\(badges.joined(separator: ", "))]"
            lines.append("- \(container.name)\(badgeText)")
            lines.append("  id: \(container.id) | distro: \(container.distro.displayName) (\(container.distro.rawValue)) | preset: \(container.softwarePreset.rawValue)")
            lines.append("  oci: \(container.ociReference.isEmpty ? "(local)" : container.ociReference) | shell: \(container.defaultShell)")
            lines.append("  resources: \(container.memoryLimitMB) MB RAM, \(container.cpuCount) vCPU | disk: \(formatBytes(container.diskBytes))")
            if let lastBooted = container.lastBootedAt {
                lines.append("  last_booted: \(ISO8601DateFormatter().string(from: lastBooted))")
            }
        }
        return scrubbedOutcome(lines.joined(separator: "\n"))
    }

    private static func formatCatalog() -> LCAgentToolExecutionOutcome {
        var lines: [String] = [
            "Optional Linux OS Distro Catalog (on-demand download; none bundled by default):",
            ""
        ]
        for distro in LCLinuxDistroID.allCases {
            var header = "- \(distro.displayName) (id='\(distro.rawValue)')"
            if let badge = distro.recommendedBadge {
                header += " [recommended_badge: \(badge)]"
            }
            lines.append(header)
            lines.append("  summary: \(distro.subtitle)")
            let ociText = distro.defaultOCIReference.isEmpty ? "(user-supplied)" : distro.defaultOCIReference
            let sizeText = distro.approximateDownloadMB > 0 ? "~\(distro.approximateDownloadMB) MB" : "varies"
            lines.append("  oci_reference: \(ociText) | download_size: \(sizeText) | pkg_mgr: \(distro.packageManagerName) | shell: \(distro.defaultShellPath)")
        }

        lines.append("")
        lines.append("Software Presets:")
        for preset in LCLinuxSoftwarePreset.allCases {
            lines.append("- \(preset.displayName) (id='\(preset.rawValue)'): \(preset.subtitle)")
        }
        return scrubbedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func formatWorkspaceStatus(manager: LCLinuxWorkspaceManager) -> LCAgentToolExecutionOutcome {
        let gh = LCLinuxGitHubService.shared
        var lines: [String] = [
            "Linux CLI Workspace Status:",
            "- runtime_state: \(manager.runtimeState.statusText)",
            "- is_running: \(manager.isRunning)",
            "- network_status: \(formatNetworkStatus(manager.networkStatus))",
            "- installed_containers: \(manager.containers.count)"
        ]
        if let active = manager.activeContainer {
            lines.append("- active_container: \(active.name) (id=\(active.id), distro=\(active.distro.rawValue), preset=\(active.softwarePreset.rawValue), \(active.memoryLimitMB)MB/\(active.cpuCount)vCPU, disk=\(formatBytes(active.diskBytes)))")
            let enabledMounts = active.hostMounts.filter(\.enabled)
            if enabledMounts.isEmpty {
                lines.append("- active_mounts: (none)")
            } else {
                let mountList = enabledMounts.map { "\($0.guestPath)\($0.readOnly ? " [ro]" : "")" }.joined(separator: ", ")
                lines.append("- active_mounts (\(enabledMounts.count)): \(mountList)")
            }
        } else {
            lines.append("- active_container: (none)")
        }

        if manager.forwardedPorts.isEmpty {
            lines.append("- forwarded_ports: (none)")
        } else {
            let formattedPorts = manager.forwardedPorts.map { "\($0.transportProtocol.rawValue)/\($0.number)" }.joined(separator: ", ")
            lines.append("- forwarded_ports (\(manager.forwardedPorts.count)): \(formattedPorts)")
        }

        if gh.isAuthenticated {
            let loginText = gh.profile.map { "@\($0.login)" } ?? "(unverified)"
            lines.append("- github_bridge: active (\(loginText), method=\(gh.authMethod), GH_TOKEN & git credential helper auto-injected)")
        } else {
            lines.append("- github_bridge: not signed in (configure PAT or OAuth Device Flow in Linux Settings)")
        }
        return scrubbedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func executeCreateOS(
        args: [String: LCJSONValue],
        manager: LCLinuxWorkspaceManager,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let distroRaw = trimmedArg(args, "distro")
        let distro: LCLinuxDistroID
        if distroRaw.isEmpty {
            distro = .alpine
        } else if let parsed = parseDistroID(distroRaw) {
            distro = parsed
        } else {
            return errorOutcome("Invalid distro '\(distroRaw)'. Allowed: \(LCLinuxDistroID.allCases.map(\.rawValue).joined(separator: ", ")).")
        }

        let explicitOCI = trimmedArg(args, "oci_reference")
        if distro == .customOCI && explicitOCI.isEmpty {
            return errorOutcome("Missing required parameter 'oci_reference' when distro='customOCI'.")
        }
        let resolvedOCI = explicitOCI.isEmpty ? distro.defaultOCIReference : explicitOCI

        let presetRaw = trimmedArg(args, "software_preset")
        let preset: LCLinuxSoftwarePreset
        if presetRaw.isEmpty {
            preset = .devGitHub
        } else if let parsed = parseSoftwarePreset(presetRaw) {
            preset = parsed
        } else {
            return errorOutcome("Invalid software_preset '\(presetRaw)'. Allowed: minimal, devGitHub, fullPolyglot.")
        }

        let explicitName = trimmedArg(args, "name")
        let resolvedName = explicitName.isEmpty ? distro.displayName : explicitName
        let rawMemoryMB = args["memory_limit_mb"]?.intValue ?? args["memory_mb"]?.intValue ?? 1024
        let memoryMB = min(max(256, rawMemoryMB), 8192)
        let cpuCount = min(max(1, args["cpu_count"]?.intValue ?? 2), 8)

        progressHandler?("Installing \(resolvedName)…", distro.displayName)
        do {
            let record = try await manager.createAndInstallOS(
                name: resolvedName,
                distro: distro,
                ociReference: resolvedOCI,
                softwarePreset: preset,
                memoryLimitMB: memoryMB,
                cpuCount: cpuCount
            )
            return scrubbedOutcome(
                """
                Created and installed Linux OS '\(record.name)':
                - container_id: \(record.id)
                - distro: \(record.distro.displayName) (\(record.distro.rawValue))
                - oci_reference: \(record.ociReference)
                - software_preset: \(record.softwarePreset.displayName) (\(record.softwarePreset.rawValue))
                - resources: \(record.memoryLimitMB) MB RAM, \(record.cpuCount) vCPU
                - disk_size: \(formatBytes(record.diskBytes))
                - default_shell: \(record.defaultShell)
                - installed: \(record.isInstalled)
                """
            )
        } catch {
            return errorOutcome("Failed to create/install Linux OS '\(resolvedName)': \(error.localizedDescription)")
        }
    }

    // MARK: - 2. linux_exec

    @MainActor
    private static func executeLinuxExec(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let command = trimmedArg(args, "command")
        guard !command.isEmpty else {
            return errorOutcome("Missing required parameter 'command' for linux_exec.")
        }

        let manager = LCLinuxWorkspaceManager.shared
        manager.ensureLoaded()

        guard let target = resolveContainer(args: args, manager: manager) else {
            return errorOutcome(noContainerGuidance(args: args, manager: manager))
        }

        let autoBoot = args["auto_boot"]?.boolValue ?? true
        let workingDirectory = nonEmptyArg(args, "working_directory")
        let requestedTimeout: Double = args["timeout_seconds"]?.doubleValue
            ?? args["timeout_seconds"]?.intValue.map(Double.init)
            ?? defaultExecTimeoutSeconds
        let timeoutSeconds = min(max(1, requestedTimeout), maxExecTimeoutSeconds)

        let needsBoot: Bool
        if case .running(let runningId) = manager.runtimeState {
            needsBoot = (runningId != target.id)
        } else {
            needsBoot = true
        }

        if needsBoot {
            guard autoBoot else {
                return errorOutcome("Linux OS '\(target.name)' (\(target.id)) is not running. Pass auto_boot=true or call linux_os_manage(action: 'start', container_id: '\(target.id)').")
            }
            progressHandler?("Booting \(target.name)…", "Auto-boot")
            do {
                try await manager.startOS(containerId: target.id)
            } catch {
                return errorOutcome("Failed to auto-boot Linux OS '\(target.name)': \(error.localizedDescription)")
            }
        }

        let previewCommand = truncateCharacters(LCAgentKeychain.scrubSecrets(from: command), limit: 64).0
        progressHandler?("Running in \(target.name)…", previewCommand)

        do {
            let result = try await manager.exec(
                command: command,
                workingDirectory: workingDirectory,
                timeoutSeconds: timeoutSeconds,
                containerId: target.id
            )

            let scrubbedStdout = LCAgentKeychain.scrubSecrets(from: result.stdout)
            let scrubbedStderr = LCAgentKeychain.scrubSecrets(from: result.stderr)
            let (clippedOut, outTruncated) = truncateCharacters(scrubbedStdout, limit: maxExecOutputChars)
            let (clippedErr, errTruncated) = truncateCharacters(scrubbedStderr, limit: maxExecOutputChars)

            var lines: [String] = [
                "Linux Exec Result (\(target.name)):",
                "- exit_code: \(result.exitCode)"
            ]
            if let sig = result.signal {
                lines.append("- signal: \(sig)")
            }
            lines.append(String(format: "- duration_seconds: %.2f", result.durationSeconds))
            lines.append("- timed_out: \(result.timedOut)")
            if let workingDirectory {
                lines.append("- working_directory: \(workingDirectory)")
            }

            if !clippedOut.isEmpty {
                lines.append("")
                lines.append("--- stdout ---")
                lines.append(clippedOut)
                if outTruncated {
                    lines.append("… [stdout truncated to \(maxExecOutputChars) chars of \(scrubbedStdout.count) chars]")
                }
            }
            if !clippedErr.isEmpty {
                lines.append("")
                lines.append("--- stderr ---")
                lines.append(clippedErr)
                if errTruncated {
                    lines.append("… [stderr truncated to \(maxExecOutputChars) chars of \(scrubbedStderr.count) chars]")
                }
            }
            if clippedOut.isEmpty && clippedErr.isEmpty {
                lines.append("- output: (empty)")
            }

            return scrubbedOutcome(lines.joined(separator: "\n"), isError: result.timedOut)
        } catch {
            return errorOutcome("linux_exec failed in '\(target.name)': \(error.localizedDescription)")
        }
    }

    // MARK: - 3. linux_fs

    @MainActor
    private static func executeLinuxFS(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action' for linux_fs. Allowed: list, read, write, mkdir, rename, delete.")
        }

        let manager = LCLinuxWorkspaceManager.shared
        manager.ensureLoaded()

        guard let target = resolveContainer(args: args, manager: manager) else {
            return errorOutcome(noContainerGuidance(args: args, manager: manager))
        }

        switch action {
        case "list":
            let rawPath = trimmedArg(args, "path")
            let guestPath = rawPath.isEmpty ? "/" : rawPath
            guard isValidGuestPath(guestPath) else {
                return errorOutcome("Invalid guest Linux path '\(guestPath)'. Must be an absolute path starting with '/'.")
            }
            do {
                let entries = try await manager.listGuestDirectory(path: guestPath, containerId: target.id)
                let sorted = entries.sorted { lhs, rhs in
                    if lhs.isDirectory != rhs.isDirectory {
                        return lhs.isDirectory
                    }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
                var lines: [String] = [
                    "Guest Directory \(target.name):\(guestPath) (\(sorted.count) item(s)):"
                ]
                if sorted.isEmpty {
                    lines.append("(empty directory)")
                } else {
                    for entry in sorted {
                        let kind = entry.isSymlink ? "link" : (entry.isDirectory ? "dir " : "file")
                        let perms = entry.permissions.isEmpty ? "---------" : entry.permissions
                        let suffix = entry.isDirectory ? "/" : ""
                        let sizeCol = entry.isDirectory ? "" : " (\(formatBytes(entry.sizeBytes)))"
                        lines.append("- [\(kind)] \(perms) \(entry.path)\(suffix)\(sizeCol)")
                    }
                }
                return scrubbedOutcome(lines.joined(separator: "\n"))
            } catch {
                return errorOutcome("linux_fs(list) failed for '\(guestPath)': \(error.localizedDescription)")
            }

        case "read":
            let guestPath = trimmedArg(args, "path")
            guard isValidGuestPath(guestPath) else {
                return errorOutcome("Missing or invalid absolute guest Linux path 'path' for linux_fs(action: 'read').")
            }
            let maxBytes = min(max(256, args["max_bytes"]?.intValue ?? defaultGuestReadBytes), maxGuestReadBytes)
            do {
                let data = try await manager.readGuestFile(path: guestPath, maxBytes: maxBytes, containerId: target.id)
                if looksBinary(data) {
                    let previewHex = data.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
                    return scrubbedOutcome(
                        """
                        Guest File \(target.name):\(guestPath) appears to be binary:
                        - bytes_read: \(data.count) (\(formatBytes(Int64(data.count))))
                        - first_64_bytes_hex: \(previewHex)
                        """
                    )
                }
                let text = String(decoding: data, as: UTF8.self)
                let scrubbed = LCAgentKeychain.scrubSecrets(from: text)
                let (clipped, wasTruncated) = truncateCharacters(scrubbed, limit: maxExecOutputChars)
                var lines: [String] = [
                    "Guest File \(target.name):\(guestPath) (\(formatBytes(Int64(data.count))), \(data.count) bytes):",
                    "",
                    clipped
                ]
                if wasTruncated {
                    lines.append("\n… [truncated to \(maxExecOutputChars) chars of \(scrubbed.count) chars]")
                }
                return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
            } catch {
                return errorOutcome("linux_fs(read) failed for '\(guestPath)': \(error.localizedDescription)")
            }

        case "write":
            let guestPath = trimmedArg(args, "path")
            guard isValidGuestPath(guestPath), guestPath != "/" else {
                return errorOutcome("Missing or invalid absolute guest Linux file path 'path' for linux_fs(action: 'write').")
            }
            guard let rawContent = args["content"]?.stringValue else {
                return errorOutcome("Missing required parameter 'content' for linux_fs(action: 'write').")
            }
            let isBase64 = args["is_base64"]?.boolValue ?? false
            let payload: Data
            if isBase64 {
                let compact = rawContent.filter { !$0.isWhitespace && !$0.isNewline }
                guard let decoded = Data(base64Encoded: compact) else {
                    return errorOutcome("Invalid base64 payload in 'content' for linux_fs(action: 'write').")
                }
                payload = decoded
            } else {
                payload = Data(rawContent.utf8)
            }
            guard payload.count <= maxGuestWriteBytes else {
                return errorOutcome("Payload exceeds \(formatBytes(Int64(maxGuestWriteBytes))) limit (\(formatBytes(Int64(payload.count)))).")
            }

            let mode: UInt32
            if let permStr = nonEmptyArg(args, "permissions") {
                guard let parsed = parsePOSIXPermissions(permStr) else {
                    return errorOutcome("Invalid POSIX octal permissions '\(permStr)'. Example: '0644' or '0755'.")
                }
                mode = parsed
            } else if let permInt = args["permissions"]?.intValue, (0...0o7777).contains(permInt) {
                mode = UInt32(permInt)
            } else {
                mode = 0o644
            }

            progressHandler?("Writing guest file…", guestPath)
            do {
                try await manager.writeGuestFile(
                    path: guestPath,
                    data: payload,
                    permissions: mode,
                    containerId: target.id
                )
                return scrubbedOutcome(
                    """
                    Wrote guest file \(target.name):\(guestPath):
                    - bytes_written: \(payload.count) (\(formatBytes(Int64(payload.count))))
                    - permissions: \(String(format: "0%03o", mode))
                    """
                )
            } catch {
                return errorOutcome("linux_fs(write) failed for '\(guestPath)': \(error.localizedDescription)")
            }

        case "mkdir":
            let guestPath = trimmedArg(args, "path")
            guard isValidGuestPath(guestPath), guestPath != "/" else {
                return errorOutcome("Missing or invalid absolute guest Linux directory path 'path' for linux_fs(action: 'mkdir').")
            }
            do {
                try await manager.createGuestDirectory(path: guestPath, containerId: target.id)
                return scrubbedOutcome("Created guest directory \(target.name):\(guestPath).")
            } catch {
                return errorOutcome("linux_fs(mkdir) failed for '\(guestPath)': \(error.localizedDescription)")
            }

        case "rename":
            let oldPath = trimmedArg(args, "old_path")
            let newPath = trimmedArg(args, "new_path")
            guard isValidGuestPath(oldPath), oldPath != "/" else {
                return errorOutcome("Missing or invalid absolute guest path 'old_path' for linux_fs(action: 'rename').")
            }
            guard isValidGuestPath(newPath), newPath != "/" else {
                return errorOutcome("Missing or invalid absolute guest path 'new_path' for linux_fs(action: 'rename').")
            }
            do {
                try await manager.renameGuestPath(from: oldPath, to: newPath, containerId: target.id)
                return scrubbedOutcome("Renamed guest path in \(target.name): '\(oldPath)' -> '\(newPath)'.")
            } catch {
                return errorOutcome("linux_fs(rename) failed: \(error.localizedDescription)")
            }

        case "delete":
            guard args["confirm"]?.boolValue == true else {
                return errorOutcome("Deleting a guest Linux path is destructive and requires explicit confirm=true.")
            }
            let guestPath = trimmedArg(args, "path")
            guard isValidGuestPath(guestPath), guestPath != "/" else {
                return errorOutcome("Missing or invalid absolute guest path 'path' for linux_fs(action: 'delete'). Deleting '/' is blocked.")
            }
            progressHandler?("Deleting guest path…", guestPath)
            do {
                try await manager.deleteGuestPath(path: guestPath, containerId: target.id)
                return scrubbedOutcome("Deleted guest path \(target.name):\(guestPath).")
            } catch {
                return errorOutcome("linux_fs(delete) failed for '\(guestPath)': \(error.localizedDescription)")
            }

        default:
            return errorOutcome("Unknown linux_fs action '\(action)'. Allowed: list, read, write, mkdir, rename, delete.")
        }
    }

    // MARK: - 4. github_manage

    @MainActor
    private static func executeGitHubManage(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action' for github_manage.")
        }

        let gh = LCLinuxGitHubService.shared

        switch action {
        case "status":
            progressHandler?("Checking GitHub status…", "api.github.com")
            await gh.refreshAuthStatus()
            var lines: [String] = [
                "GitHub Authentication & CLI Bridge Status:",
                "- authenticated: \(gh.isAuthenticated)",
                "- auth_method: \(gh.authMethod)"
            ]
            if let profile = gh.profile {
                lines.append("- login: @\(profile.login)")
                if let name = profile.name, !name.isEmpty {
                    lines.append("- name: \(name)")
                }
                if let email = profile.email, !email.isEmpty {
                    lines.append("- email: \(email)")
                }
                if let htmlURL = profile.htmlURL, !htmlURL.isEmpty {
                    lines.append("- profile_url: \(htmlURL)")
                }
            }
            if let masked = LCAgentKeychain.maskedGitHubTokenPreview() {
                lines.append("- token_preview: \(masked)")
            }
            lines.append("- scopes: \(gh.tokenScopes.isEmpty ? "(none / fine-grained token)" : gh.tokenScopes.joined(separator: ", "))")
            let oauthClientID = gh.customOAuthClientID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !oauthClientID.isEmpty {
                lines.append("- oauth_client_id: \(oauthClientID)")
            }

            if gh.isAuthenticated {
                if let (status, data) = try? await gh.apiRequest(method: "GET", path: "/rate_limit", body: nil),
                   (200...299).contains(status),
                   let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let resources = root["resources"] as? [String: Any] {
                    if let core = resources["core"] as? [String: Any],
                       let remaining = core["remaining"] as? Int,
                       let limit = core["limit"] as? Int {
                        lines.append("- rate_limit_core: \(remaining)/\(limit) remaining")
                    }
                    if let search = resources["search"] as? [String: Any],
                       let remaining = search["remaining"] as? Int,
                       let limit = search["limit"] as? Int {
                        lines.append("- rate_limit_search: \(remaining)/\(limit) remaining")
                    }
                }
                lines.append("- linux_bridge: enabled (GH_TOKEN, GITHUB_TOKEN, and /usr/local/bin/lc-git-credential-helper auto-configured in booted Linux OS)")
                lines.append("- github_search_auth: enabled (5,000 req/hr + private repo access)")
            } else {
                lines.append("- linux_bridge: inactive (sign in with a Personal Access Token or OAuth Device Flow in Linux CLI Workspace → Settings)")
            }
            return scrubbedOutcome(lines.joined(separator: "\n"))

        case "list_repos":
            let limit = min(max(1, args["limit"]?.intValue ?? 20), 100)
            let sortRaw = trimmedArg(args, "sort").lowercased()
            let sort = ["updated", "created", "pushed", "full_name"].contains(sortRaw) ? sortRaw : "updated"
            return await performGitHubJSON(
                gh: gh,
                method: "GET",
                path: "/user/repos?sort=\(sort)&per_page=\(limit)",
                context: "list_repos"
            ) { parsed in
                guard let repos = parsed as? [[String: Any]] else {
                    return errorOutcome("Unexpected response format for list_repos.")
                }
                if repos.isEmpty {
                    return scrubbedOutcome("No repositories found for the authenticated GitHub account.")
                }
                var lines: [String] = ["GitHub Repositories (\(repos.count), sort=\(sort)):"]
                for (idx, repo) in repos.enumerated() {
                    let fullName = repo["full_name"] as? String ?? "(unknown)"
                    let isPrivate = (repo["private"] as? Bool) == true
                    let visibility = isPrivate ? "private" : "public"
                    let defaultBranch = repo["default_branch"] as? String ?? "main"
                    let stars = repo["stargazers_count"] as? Int ?? 0
                    let updatedAt = repo["updated_at"] as? String ?? ""
                    let htmlURL = repo["html_url"] as? String ?? ""
                    lines.append("\(idx + 1). \(fullName) [\(visibility)] ★\(stars) | branch=\(defaultBranch) | updated=\(updatedAt)")
                    if let desc = repo["description"] as? String, !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        lines.append("   \(truncateCharacters(desc.replacingOccurrences(of: "\n", with: " "), limit: 180).0)")
                    }
                    if !htmlURL.isEmpty {
                        lines.append("   url: \(htmlURL)")
                    }
                }
                return scrubbedOutcome(lines.joined(separator: "\n"))
            }

        case "create_repo":
            guard args["confirm"]?.boolValue == true else {
                return errorOutcome("Creating a GitHub repository requires explicit confirm=true.")
            }
            let name = trimmedArg(args, "name")
            guard !name.isEmpty else {
                return errorOutcome("Missing required parameter 'name' for github_manage(action: 'create_repo').")
            }
            var body: [String: Any] = [
                "name": name,
                "private": args["private"]?.boolValue ?? true
            ]
            if let description = nonEmptyArg(args, "description") {
                body["description"] = description
            }
            progressHandler?("Creating GitHub repo…", name)
            return await performGitHubJSON(
                gh: gh,
                method: "POST",
                path: "/user/repos",
                body: body,
                context: "create_repo '\(name)'"
            ) { parsed in
                guard let repo = parsed as? [String: Any] else {
                    return errorOutcome("Unexpected response format for create_repo.")
                }
                let fullName = repo["full_name"] as? String ?? name
                let htmlURL = repo["html_url"] as? String ?? ""
                let cloneURL = repo["clone_url"] as? String ?? ""
                let isPrivate = (repo["private"] as? Bool) == true
                return scrubbedOutcome(
                    """
                    Created GitHub repository '\(fullName)':
                    - visibility: \(isPrivate ? "private" : "public")
                    - html_url: \(htmlURL)
                    - clone_url: \(cloneURL)
                    """
                )
            }

        case "list_prs":
            guard let (owner, repo) = resolveOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            let state = normalizedIssueState(args["state"]?.stringValue)
            let limit = min(max(1, args["limit"]?.intValue ?? 20), 50)
            return await performGitHubJSON(
                gh: gh,
                method: "GET",
                path: "/repos/\(owner)/\(repo)/pulls?state=\(state)&per_page=\(limit)",
                context: "list_prs '\(owner)/\(repo)'"
            ) { parsed in
                guard let prs = parsed as? [[String: Any]] else {
                    return errorOutcome("Unexpected response format for list_prs.")
                }
                if prs.isEmpty {
                    return scrubbedOutcome("No \(state) pull requests found in \(owner)/\(repo).")
                }
                var lines: [String] = ["Pull Requests in \(owner)/\(repo) (state=\(state), \(prs.count)):"]
                for pr in prs {
                    let num = pr["number"] as? Int ?? 0
                    let title = pr["title"] as? String ?? "(untitled)"
                    let prState = pr["state"] as? String ?? state
                    let draft = (pr["draft"] as? Bool) == true ? " [draft]" : ""
                    let user = (pr["user"] as? [String: Any])?["login"] as? String ?? "unknown"
                    let head = ((pr["head"] as? [String: Any])?["ref"] as? String) ?? "?"
                    let base = ((pr["base"] as? [String: Any])?["ref"] as? String) ?? "?"
                    let url = pr["html_url"] as? String ?? ""
                    lines.append("- #\(num) \(title)\(draft) [\(prState)] by @\(user) (\(head) -> \(base))")
                    if !url.isEmpty {
                        lines.append("  url: \(url)")
                    }
                }
                return scrubbedOutcome(lines.joined(separator: "\n"))
            }

        case "create_pr":
            guard args["confirm"]?.boolValue == true else {
                return errorOutcome("Creating a GitHub pull request requires explicit confirm=true.")
            }
            guard let (owner, repo) = resolveOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            let title = trimmedArg(args, "title")
            let head = trimmedArg(args, "head")
            let baseRaw = trimmedArg(args, "base")
            let base = baseRaw.isEmpty ? "main" : baseRaw
            guard !title.isEmpty else {
                return errorOutcome("Missing required parameter 'title' for github_manage(action: 'create_pr').")
            }
            guard !head.isEmpty else {
                return errorOutcome("Missing required parameter 'head' for github_manage(action: 'create_pr').")
            }
            var body: [String: Any] = [
                "title": title,
                "head": head,
                "base": base,
                "draft": args["draft"]?.boolValue ?? false
            ]
            if let prBody = args["body"]?.stringValue {
                body["body"] = prBody
            }
            progressHandler?("Creating Pull Request…", "\(owner)/\(repo)")
            return await performGitHubJSON(
                gh: gh,
                method: "POST",
                path: "/repos/\(owner)/\(repo)/pulls",
                body: body,
                context: "create_pr '\(owner)/\(repo)'"
            ) { parsed in
                guard let pr = parsed as? [String: Any] else {
                    return errorOutcome("Unexpected response format for create_pr.")
                }
                let num = pr["number"] as? Int ?? 0
                let htmlURL = pr["html_url"] as? String ?? ""
                return scrubbedOutcome(
                    """
                    Created Pull Request #\(num) in \(owner)/\(repo):
                    - title: \(title)
                    - branch: \(head) -> \(base)
                    - url: \(htmlURL)
                    """
                )
            }

        case "list_issues":
            guard let (owner, repo) = resolveOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            let state = normalizedIssueState(args["state"]?.stringValue)
            let limit = min(max(1, args["limit"]?.intValue ?? 20), 50)
            return await performGitHubJSON(
                gh: gh,
                method: "GET",
                path: "/repos/\(owner)/\(repo)/issues?state=\(state)&per_page=\(limit)",
                context: "list_issues '\(owner)/\(repo)'"
            ) { parsed in
                guard let items = parsed as? [[String: Any]] else {
                    return errorOutcome("Unexpected response format for list_issues.")
                }
                if items.isEmpty {
                    return scrubbedOutcome("No \(state) issues found in \(owner)/\(repo).")
                }
                var lines: [String] = ["Issues in \(owner)/\(repo) (state=\(state), \(items.count)):"]
                for item in items {
                    let num = item["number"] as? Int ?? 0
                    let title = item["title"] as? String ?? "(untitled)"
                    let itemState = item["state"] as? String ?? state
                    let isPR = item["pull_request"] != nil
                    let user = (item["user"] as? [String: Any])?["login"] as? String ?? "unknown"
                    let labels = (item["labels"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
                    let url = item["html_url"] as? String ?? ""
                    let kindTag = isPR ? " [PR]" : ""
                    let labelText = labels.isEmpty ? "" : " labels=\(labels.joined(separator: ","))"
                    lines.append("- #\(num) \(title)\(kindTag) [\(itemState)] by @\(user)\(labelText)")
                    if !url.isEmpty {
                        lines.append("  url: \(url)")
                    }
                }
                return scrubbedOutcome(lines.joined(separator: "\n"))
            }

        case "create_issue":
            guard let (owner, repo) = resolveOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            let title = trimmedArg(args, "title")
            guard !title.isEmpty else {
                return errorOutcome("Missing required parameter 'title' for github_manage(action: 'create_issue').")
            }
            var body: [String: Any] = ["title": title]
            if let issueBody = args["body"]?.stringValue {
                body["body"] = issueBody
            }
            if let labels = args["labels"]?.arrayValue?.compactMap(\.stringValue), !labels.isEmpty {
                body["labels"] = labels
            }
            progressHandler?("Creating GitHub issue…", "\(owner)/\(repo)")
            return await performGitHubJSON(
                gh: gh,
                method: "POST",
                path: "/repos/\(owner)/\(repo)/issues",
                body: body,
                context: "create_issue '\(owner)/\(repo)'"
            ) { parsed in
                guard let issue = parsed as? [String: Any] else {
                    return errorOutcome("Unexpected response format for create_issue.")
                }
                let num = issue["number"] as? Int ?? 0
                let htmlURL = issue["html_url"] as? String ?? ""
                return scrubbedOutcome(
                    """
                    Created Issue #\(num) in \(owner)/\(repo):
                    - title: \(title)
                    - url: \(htmlURL)
                    """
                )
            }

        case "list_workflows":
            guard let (owner, repo) = resolveOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            let limit = min(max(1, args["limit"]?.intValue ?? 20), 50)
            return await performGitHubJSON(
                gh: gh,
                method: "GET",
                path: "/repos/\(owner)/\(repo)/actions/workflows?per_page=\(limit)",
                context: "list_workflows '\(owner)/\(repo)'"
            ) { parsed in
                guard let root = parsed as? [String: Any],
                      let workflows = root["workflows"] as? [[String: Any]] else {
                    return errorOutcome("Unexpected response format for list_workflows.")
                }
                if workflows.isEmpty {
                    return scrubbedOutcome("No GitHub Actions workflows found in \(owner)/\(repo).")
                }
                var lines: [String] = ["GitHub Actions Workflows in \(owner)/\(repo) (\(workflows.count)):"]
                for wf in workflows {
                    let id = (wf["id"] as? NSNumber)?.int64Value ?? 0
                    let name = wf["name"] as? String ?? "(unnamed)"
                    let path = wf["path"] as? String ?? ""
                    let state = wf["state"] as? String ?? ""
                    lines.append("- \(name) (id=\(id), state=\(state)) | \(path)")
                }
                return scrubbedOutcome(lines.joined(separator: "\n"))
            }

        case "dispatch_workflow":
            guard args["confirm"]?.boolValue == true else {
                return errorOutcome("Dispatching a GitHub Actions workflow requires explicit confirm=true.")
            }
            guard let (owner, repo) = resolveOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            let workflowID = trimmedArg(args, "workflow_id")
            let ref = trimmedArg(args, "ref")
            guard !workflowID.isEmpty, isSafeGitHubPathSegment(workflowID) else {
                return errorOutcome("Missing or invalid 'workflow_id' for github_manage(action: 'dispatch_workflow').")
            }
            guard !ref.isEmpty else {
                return errorOutcome("Missing required parameter 'ref' for github_manage(action: 'dispatch_workflow').")
            }
            var body: [String: Any] = ["ref": ref]
            if let inputsObj = args["inputs"]?.objectValue {
                body["inputs"] = jsonValueToAny(.object(inputsObj))
            }
            progressHandler?("Dispatching workflow…", "\(owner)/\(repo) (\(workflowID))")
            do {
                let (statusCode, data) = try await gh.apiRequest(
                    method: "POST",
                    path: "/repos/\(owner)/\(repo)/actions/workflows/\(workflowID)/dispatches",
                    body: body
                )
                guard (200...299).contains(statusCode) else {
                    return formatGitHubAPIError(statusCode: statusCode, data: data, context: "dispatch_workflow '\(owner)/\(repo)/\(workflowID)'")
                }
                return scrubbedOutcome(
                    """
                    Dispatched GitHub Actions workflow '\(workflowID)' in \(owner)/\(repo):
                    - ref: \(ref)
                    - http_status: \(statusCode)
                    """
                )
            } catch {
                return errorOutcome("github_manage(dispatch_workflow) failed: \(error.localizedDescription)")
            }

        case "list_releases":
            guard let (owner, repo) = resolveOwnerRepo(args: args) else {
                return errorOutcome("Missing or invalid 'owner' and 'repo' parameters (or 'owner/repo' in 'repo').")
            }
            let limit = min(max(1, args["limit"]?.intValue ?? 10), 30)
            return await performGitHubJSON(
                gh: gh,
                method: "GET",
                path: "/repos/\(owner)/\(repo)/releases?per_page=\(limit)",
                context: "list_releases '\(owner)/\(repo)'"
            ) { parsed in
                guard let releases = parsed as? [[String: Any]] else {
                    return errorOutcome("Unexpected response format for list_releases.")
                }
                if releases.isEmpty {
                    return scrubbedOutcome("No releases found for \(owner)/\(repo).")
                }
                var lines: [String] = ["GitHub Releases for \(owner)/\(repo) (\(releases.count)):"]
                for release in releases {
                    let tag = release["tag_name"] as? String ?? "(untagged)"
                    let name = (release["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let publishedAt = release["published_at"] as? String ?? ""
                    let draft = (release["draft"] as? Bool) == true
                    let prerelease = (release["prerelease"] as? Bool) == true
                    var flags: [String] = []
                    if draft { flags.append("draft") }
                    if prerelease { flags.append("prerelease") }
                    let flagStr = flags.isEmpty ? "" : " [\(flags.joined(separator: ", "))]"
                    let titleStr = (!name.isEmpty && name != tag) ? " — \(name)" : ""
                    lines.append("- \(tag)\(titleStr)\(flagStr) | published=\(publishedAt)")
                    let assets = release["assets"] as? [[String: Any]] ?? []
                    for asset in assets {
                        let assetName = asset["name"] as? String ?? "(unnamed)"
                        let size = (asset["size"] as? NSNumber)?.int64Value ?? 0
                        let dlURL = asset["browser_download_url"] as? String ?? ""
                        lines.append("  • \(assetName) (\(formatBytes(size))) | \(dlURL)")
                    }
                }
                return scrubbedOutcome(lines.joined(separator: "\n"))
            }

        case "api_get":
            let apiPath = trimmedArg(args, "path")
            guard isValidGitHubAPIPath(apiPath) else {
                return errorOutcome("Invalid 'path' for github_manage(action: 'api_get'). Must start with '/' on api.github.com (no '//', whitespace, or '..').")
            }
            do {
                let (statusCode, data) = try await gh.apiRequest(method: "GET", path: apiPath, body: nil)
                guard (200...299).contains(statusCode) else {
                    return formatGitHubAPIError(statusCode: statusCode, data: data, context: "api_get '\(apiPath)'")
                }
                let formatted: String
                if let obj = try? JSONSerialization.jsonObject(with: data),
                   let prettyData = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
                   let prettyStr = String(data: prettyData, encoding: .utf8) {
                    formatted = prettyStr
                } else {
                    formatted = String(decoding: data, as: UTF8.self)
                }
                let scrubbed = LCAgentKeychain.scrubSecrets(from: formatted)
                let (clipped, truncated) = truncateCharacters(scrubbed, limit: maxGitHubBodyChars)
                var out = "GET https://api.github.com\(apiPath) (HTTP \(statusCode)):\n\n\(clipped)"
                if truncated {
                    out += "\n… [truncated to \(maxGitHubBodyChars) chars of \(scrubbed.count) chars]"
                }
                return LCAgentToolExecutionOutcome(content: out)
            } catch {
                return errorOutcome("github_manage(api_get) failed: \(error.localizedDescription)")
            }

        case "set_token":
            let rawToken = args["token"]?.stringValue ?? ""
            let cleanedToken = LCAgentKeychain.sanitizeSecret(rawToken)
            guard !cleanedToken.isEmpty else {
                return errorOutcome("Missing required parameter 'token' for github_manage(action: 'set_token').")
            }
            progressHandler?("Verifying GitHub token…", "api.github.com")
            do {
                let profile = try await gh.savePersonalAccessToken(cleanedToken)
                var lines: [String] = [
                    "Saved GitHub Personal Access Token to Keychain and verified authentication:",
                    "- authenticated: \(gh.isAuthenticated)",
                    "- auth_method: \(gh.authMethod)",
                    "- login: @\(profile.login)"
                ]
                if let name = profile.name, !name.isEmpty {
                    lines.append("- name: \(name)")
                }
                if let masked = LCAgentKeychain.maskedGitHubTokenPreview() {
                    lines.append("- token_preview: \(masked)")
                }
                lines.append("- scopes: \(gh.tokenScopes.isEmpty ? "(none / fine-grained token)" : gh.tokenScopes.joined(separator: ", "))")
                lines.append("- linux_bridge: synced (GH_TOKEN, GITHUB_TOKEN, and git credential helper updated)")
                return scrubbedOutcome(lines.joined(separator: "\n"))
            } catch {
                var detail = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
                detail = detail.replacingOccurrences(of: cleanedToken, with: "[REDACTED]")
                if !rawToken.isEmpty {
                    detail = detail.replacingOccurrences(of: rawToken, with: "[REDACTED]")
                }
                return LCAgentToolExecutionOutcome(
                    content: "Failed to save/verify GitHub token: \(detail)",
                    isError: true
                )
            }

        case "sign_out":
            guard args["confirm"]?.boolValue == true else {
                return errorOutcome("Signing out of GitHub removes the stored Keychain token and requires explicit confirm=true.")
            }
            let previousLogin = gh.profile?.login
            gh.signOut()
            var lines: [String] = [
                "Signed out of GitHub:",
                "- authenticated: \(gh.isAuthenticated)",
                "- keychain_token_deleted: true",
                "- linux_bridge: cleared"
            ]
            if let previousLogin, !previousLogin.isEmpty {
                lines.append("- previous_account: @\(previousLogin)")
            }
            return scrubbedOutcome(lines.joined(separator: "\n"))

        case "set_oauth_client_id":
            guard let rawClientId = args["client_id"]?.stringValue else {
                return errorOutcome("Missing required parameter 'client_id' for github_manage(action: 'set_oauth_client_id'). Pass an empty string to clear.")
            }
            let trimmedClientId = rawClientId.trimmingCharacters(in: .whitespacesAndNewlines)
            gh.customOAuthClientID = trimmedClientId
            if trimmedClientId.isEmpty {
                return scrubbedOutcome("Cleared custom GitHub OAuth App Client ID.")
            }
            return scrubbedOutcome(
                """
                Updated GitHub OAuth App Client ID:
                - oauth_client_id: \(trimmedClientId)
                - persisted: true
                """
            )

        default:
            return errorOutcome("Unknown github_manage action '\(action)'. Allowed: status, set_token, sign_out, set_oauth_client_id, list_repos, create_repo, list_prs, create_pr, list_issues, create_issue, list_workflows, dispatch_workflow, list_releases, api_get.")
        }
    }

    @MainActor
    private static func performGitHubJSON(
        gh: LCLinuxGitHubService,
        method: String,
        path: String,
        body: [String: Any]? = nil,
        context: String,
        format: (Any) -> LCAgentToolExecutionOutcome
    ) async -> LCAgentToolExecutionOutcome {
        do {
            let (statusCode, data) = try await gh.apiRequest(method: method, path: path, body: body)
            guard (200...299).contains(statusCode) else {
                return formatGitHubAPIError(statusCode: statusCode, data: data, context: context)
            }
            let parsed = try JSONSerialization.jsonObject(with: data)
            return format(parsed)
        } catch {
            return errorOutcome("github_manage(\(context)) failed: \(error.localizedDescription)")
        }
    }

    private static func formatGitHubAPIError(
        statusCode: Int,
        data: Data,
        context: String
    ) -> LCAgentToolExecutionOutcome {
        var parts = ["GitHub API error (HTTP \(statusCode)) for \(context)"]
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let message = obj["message"] as? String, !message.isEmpty {
                parts.append(message)
            }
            if let errors = obj["errors"] as? [[String: Any]] {
                let details = errors.compactMap { $0["message"] as? String ?? $0["code"] as? String }
                if !details.isEmpty {
                    parts.append(details.joined(separator: "; "))
                }
            }
        }
        return errorOutcome(parts.joined(separator: " — "))
    }

    // MARK: - 5. linux_browser

    @MainActor
    private static func executeLinuxBrowser(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action'.")
        }

        let browser = LCLinuxBrowserManager.shared
        browser.ensureInitialTab()

        let requestedTabIdRaw = nonEmptyArg(args, "tab_id")
        let parsedTabId: UUID?
        if let requestedTabIdRaw {
            guard let uuid = UUID(uuidString: requestedTabIdRaw) else {
                return errorOutcome("Invalid 'tab_id' UUID: '\(requestedTabIdRaw)'.")
            }
            guard browser.tabs.contains(where: { $0.id == uuid }) else {
                return errorOutcome("Browser tab '\(requestedTabIdRaw)' not found. Call linux_browser(action: 'list_tabs') to see open tab IDs.")
            }
            parsedTabId = uuid
        } else {
            parsedTabId = nil
        }

        switch action {
        case "navigate":
            guard let rawURL = nonEmptyArg(args, "url") else {
                return errorOutcome("Missing required parameter 'url' for linux_browser(action: 'navigate').")
            }
            let openNewTab = args["new_tab"]?.boolValue ?? false
            let openUI = args["open_ui"]?.boolValue ?? false
            progressHandler?("Loading in Linux Browser…", rawURL)

            let targetTab: LCLinuxBrowserTabModel
            if openNewTab {
                targetTab = browser.newTab(urlString: rawURL, select: true)
            } else {
                browser.navigate(rawURL, inTabId: parsedTabId)
                guard let tab = browser.tab(for: parsedTabId) else {
                    return errorOutcome("Failed to resolve browser tab.")
                }
                targetTab = tab
            }

            if openUI {
                DataManager.shared.model.openLinuxWorkspace(tab: .browser)
            }

            // Allow a short settle window (up to ~2s) for localhost/fast pages to finish loading.
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(100))
                if !targetTab.isLoading && !targetTab.urlString.isEmpty {
                    break
                }
            }

            var lines: [String] = [
                "Linux Browser navigated:",
                "- tab_id: \(targetTab.id.uuidString)",
                "- requested: \(rawURL)",
                "- current_url: \(targetTab.urlString.isEmpty ? "(loading)" : targetTab.urlString)",
                "- title: \(targetTab.displayTitle)",
                "- is_loading: \(targetTab.isLoading)",
                "- console_errors: \(targetTab.errorConsoleCount)"
            ]
            if let lastError = targetTab.lastError, !lastError.isEmpty {
                lines.append("- last_error: \(lastError)")
            }
            if openUI {
                lines.append("- ui_opened: true")
            }
            return scrubbedOutcome(lines.joined(separator: "\n"))

        case "list_tabs":
            let linuxManager = LCLinuxWorkspaceManager.shared
            linuxManager.ensureLoaded()
            let activeId = browser.activeTab?.id
            var lines: [String] = [
                "Linux Browser Tabs (\(browser.tabs.count)):"
            ]
            for tab in browser.tabs {
                let marker = (tab.id == activeId) ? " [active]" : ""
                lines.append("- \(tab.displayTitle)\(marker)")
                lines.append("  id: \(tab.id.uuidString)")
                lines.append("  url: \(tab.urlString.isEmpty ? "(start page)" : tab.urlString)")
                lines.append("  loading: \(tab.isLoading) | ua: \(tab.userAgentMode.rawValue) | console: \(tab.consoleLogs.count) (\(tab.errorConsoleCount) errors) | network: \(tab.networkLogs.count)")
                if let err = tab.lastError, !err.isEmpty {
                    lines.append("  last_error: \(err)")
                }
            }
            let tcpPorts = linuxManager.forwardedPorts.filter { $0.transportProtocol == .tcp }
            if !tcpPorts.isEmpty {
                lines.append("")
                lines.append("Forwarded Localhost Ports:")
                for port in tcpPorts {
                    lines.append("  • http://127.0.0.1:\(port.number)")
                }
            }
            return scrubbedOutcome(lines.joined(separator: "\n"))

        case "read_console":
            guard let targetTab = browser.tab(for: parsedTabId) else {
                return errorOutcome("No active browser tab.")
            }
            let levelRaw = trimmedArg(args, "level").lowercased()
            let filterLevel: LCBrowserConsoleLevel?
            if levelRaw.isEmpty || levelRaw == "all" {
                filterLevel = nil
            } else if let parsedLevel = LCBrowserConsoleLevel(rawValue: levelRaw) {
                filterLevel = parsedLevel
            } else {
                return errorOutcome("Invalid console level '\(levelRaw)'. Allowed: all, log, info, warn, error, debug.")
            }
            let limit = max(1, min(args["limit"]?.intValue ?? 50, 300))
            let filtered = targetTab.consoleLogs.filter { entry in
                guard let filterLevel else { return true }
                return entry.level == filterLevel
            }
            let slice = Array(filtered.suffix(limit))
            var lines: [String] = [
                "Browser Console Logs (showing \(slice.count) of \(filtered.count) matching, tab: \(targetTab.displayTitle), url: \(targetTab.urlString)):"
            ]
            if slice.isEmpty {
                lines.append("  (no console entries)")
            } else {
                let formatter = ISO8601DateFormatter()
                for entry in slice {
                    let ts = formatter.string(from: entry.timestamp)
                    let src = entry.source.isEmpty ? "" : " (\(entry.source))"
                    lines.append("[\(ts)] [\(entry.level.rawValue.uppercased())] \(entry.message)\(src)")
                }
            }
            let (output, wasTruncated) = truncateCharacters(lines.joined(separator: "\n"), limit: maxExecOutputChars)
            return scrubbedOutcome(wasTruncated ? output + "\n… [truncated]" : output)

        case "read_network":
            guard let targetTab = browser.tab(for: parsedTabId) else {
                return errorOutcome("No active browser tab.")
            }
            let limit = max(1, min(args["limit"]?.intValue ?? 50, 200))
            let slice = Array(targetTab.networkLogs.suffix(limit))
            var lines: [String] = [
                "Browser Network Requests (showing \(slice.count) of \(targetTab.networkLogs.count), tab: \(targetTab.displayTitle), url: \(targetTab.urlString)):"
            ]
            if slice.isEmpty {
                lines.append("  (no network requests captured)")
            } else {
                for entry in slice {
                    let statusText = entry.status == 0 ? "ERR" : "\(entry.status)"
                    var row = "- [\(entry.kind.rawValue.uppercased())] \(entry.method) \(statusText) (\(entry.durationMs)ms) \(entry.url)"
                    if let err = entry.error, !err.isEmpty {
                        row += " — error: \(err)"
                    }
                    lines.append(row)
                }
            }
            let (output, wasTruncated) = truncateCharacters(lines.joined(separator: "\n"), limit: maxExecOutputChars)
            return scrubbedOutcome(wasTruncated ? output + "\n… [truncated]" : output)

        case "eval_js":
            guard let script = nonEmptyArg(args, "script") else {
                return errorOutcome("Missing required parameter 'script' for linux_browser(action: 'eval_js').")
            }
            guard let targetTab = browser.tab(for: parsedTabId) else {
                return errorOutcome("No active browser tab.")
            }
            progressHandler?("Evaluating JavaScript…", targetTab.displayTitle)
            do {
                let rawResult = try await browser.evaluateJavaScript(script, tabId: targetTab.id)
                let (clamped, wasTruncated) = truncateCharacters(rawResult, limit: maxExecOutputChars)
                let body = """
                JavaScript Result (tab: \(targetTab.displayTitle), url: \(targetTab.urlString)):
                \(clamped)\(wasTruncated ? "\n… [truncated]" : "")
                """
                return scrubbedOutcome(body)
            } catch {
                return errorOutcome(error.localizedDescription)
            }

        case "snapshot":
            guard let targetTab = browser.tab(for: parsedTabId) else {
                return errorOutcome("No active browser tab.")
            }
            progressHandler?("Capturing browser snapshot…", targetTab.displayTitle)
            do {
                let jpegData = try await browser.captureSnapshotJPEG(tabId: targetTab.id)
                let base64 = jpegData.base64EncodedString()
                let summary = """
                Captured browser JPEG snapshot:
                - tab_id: \(targetTab.id.uuidString)
                - title: \(targetTab.displayTitle)
                - url: \(targetTab.urlString.isEmpty ? "(start page)" : targetTab.urlString)
                - bytes: \(jpegData.count)
                - console_errors: \(targetTab.errorConsoleCount)
                """
                return LCAgentToolExecutionOutcome(
                    content: LCAgentKeychain.scrubSecrets(from: summary),
                    isError: false,
                    imageBase64: base64
                )
            } catch {
                return errorOutcome(error.localizedDescription)
            }

        case "reload":
            guard let targetTab = browser.tab(for: parsedTabId) else {
                return errorOutcome("No active browser tab.")
            }
            progressHandler?("Reloading page…", targetTab.displayTitle)
            targetTab.reload()
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(100))
                if !targetTab.isLoading {
                    break
                }
            }
            return scrubbedOutcome(
                """
                Reloaded browser tab:
                - tab_id: \(targetTab.id.uuidString)
                - title: \(targetTab.displayTitle)
                - current_url: \(targetTab.urlString.isEmpty ? "(start page)" : targetTab.urlString)
                - is_loading: \(targetTab.isLoading)
                - can_go_back: \(targetTab.canGoBack)
                - can_go_forward: \(targetTab.canGoForward)
                """
            )

        case "stop":
            guard let targetTab = browser.tab(for: parsedTabId) else {
                return errorOutcome("No active browser tab.")
            }
            targetTab.stopLoading()
            return scrubbedOutcome(
                """
                Stopped loading browser tab:
                - tab_id: \(targetTab.id.uuidString)
                - title: \(targetTab.displayTitle)
                - current_url: \(targetTab.urlString.isEmpty ? "(start page)" : targetTab.urlString)
                - is_loading: \(targetTab.isLoading)
                """
            )

        case "back":
            guard let targetTab = browser.tab(for: parsedTabId) else {
                return errorOutcome("No active browser tab.")
            }
            guard targetTab.canGoBack else {
                return errorOutcome("Browser tab '\(targetTab.displayTitle)' has no back history.")
            }
            targetTab.goBack()
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(100))
                if !targetTab.isLoading {
                    break
                }
            }
            return scrubbedOutcome(
                """
                Navigated back in browser tab:
                - tab_id: \(targetTab.id.uuidString)
                - title: \(targetTab.displayTitle)
                - current_url: \(targetTab.urlString.isEmpty ? "(start page)" : targetTab.urlString)
                - is_loading: \(targetTab.isLoading)
                - can_go_back: \(targetTab.canGoBack)
                - can_go_forward: \(targetTab.canGoForward)
                """
            )

        case "forward":
            guard let targetTab = browser.tab(for: parsedTabId) else {
                return errorOutcome("No active browser tab.")
            }
            guard targetTab.canGoForward else {
                return errorOutcome("Browser tab '\(targetTab.displayTitle)' has no forward history.")
            }
            targetTab.goForward()
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(100))
                if !targetTab.isLoading {
                    break
                }
            }
            return scrubbedOutcome(
                """
                Navigated forward in browser tab:
                - tab_id: \(targetTab.id.uuidString)
                - title: \(targetTab.displayTitle)
                - current_url: \(targetTab.urlString.isEmpty ? "(start page)" : targetTab.urlString)
                - is_loading: \(targetTab.isLoading)
                - can_go_back: \(targetTab.canGoBack)
                - can_go_forward: \(targetTab.canGoForward)
                """
            )

        case "set_user_agent":
            guard let targetTab = browser.tab(for: parsedTabId) else {
                return errorOutcome("No active browser tab.")
            }
            let modeRaw = trimmedArg(args, "mode").lowercased()
            guard let mode = LCBrowserUserAgentMode(rawValue: modeRaw) else {
                return errorOutcome("Invalid or missing 'mode' for linux_browser(action: 'set_user_agent'). Allowed: mobile, desktop.")
            }
            let previous = targetTab.userAgentMode
            targetTab.setUserAgentMode(mode)
            if previous != mode {
                for _ in 0..<10 {
                    try? await Task.sleep(for: .milliseconds(100))
                    if !targetTab.isLoading {
                        break
                    }
                }
            }
            return scrubbedOutcome(
                """
                Set browser User-Agent mode:
                - tab_id: \(targetTab.id.uuidString)
                - previous_mode: \(previous.rawValue)
                - user_agent_mode: \(targetTab.userAgentMode.rawValue)
                - current_url: \(targetTab.urlString.isEmpty ? "(start page)" : targetTab.urlString)
                - reloaded: \(previous != mode && !targetTab.urlString.isEmpty)
                """
            )

        case "list_bookmarks":
            var lines: [String] = ["Linux Browser Bookmarks (\(browser.bookmarks.count)):"]
            if browser.bookmarks.isEmpty {
                lines.append("  (none)")
            } else {
                for bookmark in browser.bookmarks {
                    lines.append("- \(bookmark.title) | url: \(bookmark.url) | id: \(bookmark.id.uuidString)")
                }
            }
            return scrubbedOutcome(lines.joined(separator: "\n"))

        case "add_bookmark":
            let targetTab = browser.tab(for: parsedTabId)
            let rawURL = nonEmptyArg(args, "url") ?? targetTab?.urlString.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawURL.isEmpty, let resolvedURL = LCLinuxBrowserManager.resolveURL(from: rawURL) else {
                return errorOutcome("Missing or invalid 'url' for linux_browser(action: 'add_bookmark') (and active tab has no loaded URL).")
            }
            let titleArg = nonEmptyArg(args, "title") ?? targetTab?.displayTitle
            let normalizedURL = resolvedURL.absoluteString
            browser.addBookmark(title: titleArg, url: normalizedURL)
            if let saved = browser.bookmarks.first(where: { $0.url.caseInsensitiveCompare(normalizedURL) == .orderedSame }) {
                return scrubbedOutcome(
                    """
                    Saved browser bookmark:
                    - id: \(saved.id.uuidString)
                    - title: \(saved.title)
                    - url: \(saved.url)
                    - total_bookmarks: \(browser.bookmarks.count)
                    """
                )
            }
            return errorOutcome("Failed to save bookmark for '\(rawURL)'.")

        case "remove_bookmark":
            let rawId = nonEmptyArg(args, "bookmark_id") ?? nonEmptyArg(args, "id")
            let rawURL = nonEmptyArg(args, "url")
            guard rawId != nil || rawURL != nil else {
                return errorOutcome("Missing required parameter 'id' (or 'bookmark_id') or 'url' for linux_browser(action: 'remove_bookmark').")
            }

            var matched: LCBrowserBookmark? = nil
            if let rawId {
                guard let uuid = UUID(uuidString: rawId) else {
                    return errorOutcome("Invalid bookmark UUID '\(rawId)'.")
                }
                matched = browser.bookmarks.first(where: { $0.id == uuid })
            }
            if matched == nil, let rawURL {
                let normalizedURL = LCLinuxBrowserManager.resolveURL(from: rawURL)?.absoluteString ?? rawURL
                matched = browser.bookmarks.first(where: {
                    $0.url.caseInsensitiveCompare(rawURL) == .orderedSame
                        || $0.url.caseInsensitiveCompare(normalizedURL) == .orderedSame
                })
            }
            guard let bookmark = matched else {
                return errorOutcome("No matching browser bookmark found. Call linux_browser(action: 'list_bookmarks') to see saved bookmarks.")
            }
            browser.removeBookmark(id: bookmark.id)
            return scrubbedOutcome(
                """
                Removed browser bookmark '\(bookmark.title)' (\(bookmark.url)):
                - id: \(bookmark.id.uuidString)
                - remaining_bookmarks: \(browser.bookmarks.count)
                """
            )

        case "list_history":
            let limit = max(1, min(args["limit"]?.intValue ?? 30, 100))
            let slice = Array(browser.recentURLs.prefix(limit))
            var lines: [String] = [
                "Linux Browser Recent History (showing \(slice.count) of \(browser.recentURLs.count)):"
            ]
            if slice.isEmpty {
                lines.append("  (empty)")
            } else {
                for (index, url) in slice.enumerated() {
                    lines.append("\(index + 1). \(url)")
                }
            }
            return scrubbedOutcome(lines.joined(separator: "\n"))

        case "clear_history":
            let previousCount = browser.recentURLs.count
            browser.clearRecentURLs()
            return scrubbedOutcome(
                """
                Cleared Linux browser recent history.
                - cleared_entries: \(previousCount)
                - remaining_entries: \(browser.recentURLs.count)
                """
            )

        case "close_tab":
            guard let targetTab = browser.tab(for: parsedTabId) else {
                return errorOutcome("No browser tab available to close.")
            }
            let closedId = targetTab.id.uuidString
            let closedTitle = targetTab.displayTitle
            browser.closeTab(id: targetTab.id)
            return scrubbedOutcome(
                """
                Closed browser tab '\(closedTitle)' (\(closedId)).
                - remaining_tabs: \(browser.tabs.count)
                - active_tab_id: \(browser.activeTab?.id.uuidString ?? "none")
                """
            )

        default:
            return errorOutcome("Unknown linux_browser action '\(action)'. Allowed: navigate, reload, stop, back, forward, set_user_agent, list_tabs, list_bookmarks, add_bookmark, remove_bookmark, list_history, clear_history, read_console, read_network, eval_js, snapshot, close_tab.")
        }
    }

    // MARK: - Resolution & Validation Helpers

    @MainActor
    private static func resolveContainer(
        args: [String: LCJSONValue],
        manager: LCLinuxWorkspaceManager
    ) -> LCLinuxContainerRecord? {
        let query = trimmedArg(args, "container_id")
        if !query.isEmpty {
            if let byId = manager.containers.first(where: { $0.id == query }) {
                return byId
            }
            if let byName = manager.containers.first(where: { $0.name.caseInsensitiveCompare(query) == .orderedSame }) {
                return byName
            }
            return nil
        }
        return manager.activeContainer ?? manager.containers.first
    }

    @MainActor
    private static func noContainerGuidance(
        args: [String: LCJSONValue],
        manager: LCLinuxWorkspaceManager
    ) -> String {
        let query = trimmedArg(args, "container_id")
        if !query.isEmpty {
            let available = manager.containers.map { "\($0.name) (\($0.id))" }.joined(separator: ", ")
            if available.isEmpty {
                return "Linux container '\(query)' not found — no Linux OS is installed yet. Use linux_os_manage(action: 'create', distro: 'alpine') first."
            }
            return "Linux container '\(query)' not found. Installed containers: \(available)."
        }
        return "No Linux OS is installed. All distros are optional downloads — call linux_os_manage(action: 'catalog') or linux_os_manage(action: 'create', distro: 'alpine') first."
    }

    private static func parseDistroID(_ raw: String) -> LCLinuxDistroID? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = LCLinuxDistroID(rawValue: trimmed) {
            return exact
        }
        switch trimmed.lowercased() {
        case "alpine": return .alpine
        case "debian": return .debian
        case "ubuntu": return .ubuntu
        case "arch", "archlinux": return .arch
        case "fedora": return .fedora
        case "void", "voidlinux", "void_linux", "void-linux": return .voidLinux
        case "kali": return .kali
        case "nix", "nixos": return .nixos
        case "customoci", "custom_oci", "custom-oci", "oci": return .customOCI
        case "customarchive", "custom_archive", "custom-archive", "archive": return .customArchive
        default: return nil
        }
    }

    private static func parseSoftwarePreset(_ raw: String) -> LCLinuxSoftwarePreset? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = LCLinuxSoftwarePreset(rawValue: trimmed) {
            return exact
        }
        switch trimmed.lowercased() {
        case "minimal", "base": return .minimal
        case "devgithub", "dev_github", "dev-github", "dev": return .devGitHub
        case "fullpolyglot", "full_polyglot", "full-polyglot", "full", "polyglot": return .fullPolyglot
        default: return nil
        }
    }

    private static func isValidGuestPath(_ path: String) -> Bool {
        !path.isEmpty
            && path.hasPrefix("/")
            && !path.contains("\0")
            && !path.contains("\n")
            && !path.contains("\r")
    }

    private static func parsePOSIXPermissions(_ raw: String) -> UInt32? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let octalStr = trimmed.hasPrefix("0o") || trimmed.hasPrefix("0O")
            ? String(trimmed.dropFirst(2))
            : trimmed
        guard !octalStr.isEmpty, octalStr.count <= 4,
              octalStr.allSatisfy({ $0 >= "0" && $0 <= "7" }),
              let value = UInt32(octalStr, radix: 8),
              value <= 0o7777 else {
            return nil
        }
        return value
    }

    private static func formatNetworkStatus(_ status: LinuxNetworkStatus?) -> String {
        guard let status else { return "offline" }
        return String(describing: status)
    }

    private static func resolveOwnerRepo(args: [String: LCJSONValue]) -> (String, String)? {
        let ownerArg = trimmedArg(args, "owner")
        let repoArg = trimmedArg(args, "repo")

        let owner: String
        let repo: String
        if ownerArg.isEmpty, repoArg.contains("/") {
            let parts = repoArg.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            owner = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            repo = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            owner = ownerArg
            repo = repoArg
        }

        guard isSafeGitHubPathSegment(owner), isSafeGitHubPathSegment(repo) else {
            return nil
        }
        return (owner, repo)
    }

    private static func isSafeGitHubPathSegment(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 128, value != ".", value != ".." else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func isValidGitHubAPIPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"),
              !path.hasPrefix("//"),
              !path.contains(".."),
              !path.contains("\0"),
              !path.contains(" "),
              !path.contains("\n"),
              !path.contains("\r"),
              !path.contains("\\") else {
            return false
        }
        return URL(string: "https://api.github.com\(path)")?.host?.lowercased() == "api.github.com"
    }

    private static func normalizedIssueState(_ raw: String?) -> String {
        switch (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "closed": return "closed"
        case "all": return "all"
        default: return "open"
        }
    }

    private static func jsonValueToAny(_ value: LCJSONValue) -> Any {
        switch value {
        case .null:
            return NSNull()
        case .bool(let b):
            return b
        case .int(let i):
            return i
        case .double(let d):
            return d
        case .string(let s):
            return s
        case .array(let arr):
            return arr.map { jsonValueToAny($0) }
        case .object(let dict):
            var result: [String: Any] = [:]
            result.reserveCapacity(dict.count)
            for (k, v) in dict {
                result[k] = jsonValueToAny(v)
            }
            return result
        }
    }

    // MARK: - Sandbox Local Path Resolution (for import_archive)

    private enum LocalPathResolution {
        case success(URL)
        case failure(LCAgentToolExecutionOutcome)
    }

    private static func resolveAllowedLocalPath(_ rawPath: String) -> LocalPathResolution {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\\"), !trimmed.contains("\0") else {
            return .failure(errorOutcome("Invalid path '\(rawPath)'."))
        }

        let allowedRoots: [(prefix: String, url: URL)] = [
            ("documents/", LCPath.docPath),
            ("studioprojects/", LCPath.studioProjectsPath),
            ("appgroup/", LCPath.lcGroupDocPath),
            ("modules/", LCPath.modulePath),
            ("linuxshared/", LCPath.linuxSharedPath),
            ("tmp/", FileManager.default.temporaryDirectory)
        ]

        let fm = FileManager.default

        if trimmed.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL
            for (_, root) in allowedRoots {
                let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
                let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
                if candidate.path.hasPrefix(rootPrefix) && candidate.path != canonicalRoot {
                    return .success(candidate)
                }
            }
            return .failure(errorOutcome("Blocked out-of-sandbox path '\(rawPath)'. Allowed roots: Documents/, StudioProjects/, AppGroup/, Modules/, LinuxShared/, and tmp/."))
        }

        let lowered = trimmed.lowercased()
        for (prefix, root) in allowedRoots {
            if lowered.hasPrefix(prefix) {
                let remainder = String(trimmed.dropFirst(prefix.count))
                do {
                    let resolved = try resolveSafeRelativePath(rootURL: root, relativePath: remainder)
                    return .success(resolved)
                } catch {
                    return .failure(errorOutcome(error.localizedDescription))
                }
            }
        }

        for (_, root) in allowedRoots {
            if let resolved = try? resolveSafeRelativePath(rootURL: root, relativePath: trimmed),
               fm.fileExists(atPath: resolved.path) {
                return .success(resolved)
            }
        }

        return .failure(errorOutcome("Could not find '\(rawPath)' inside Documents/, StudioProjects/, AppGroup/, Modules/, LinuxShared/, or tmp/."))
    }

    private static func resolveSafeRelativePath(rootURL: URL, relativePath: String) throws -> URL {
        let fm = FileManager.default
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw LCStudioProjectStoreError.fileNotFound(relativePath)
        }

        let canonicalRootURL = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let canonicalRootPath = canonicalRootURL.path
        let rootPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"

        var trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") && trimmed.count > 1 {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }

        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }
        for comp in components where comp.isEmpty || comp == "." || comp == ".." {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }

        var cursor = canonicalRootURL
        for comp in components {
            cursor.appendPathComponent(comp)
            if let values = try? cursor.resourceValues(forKeys: [.isSymbolicLinkKey]),
               values.isSymbolicLink == true {
                throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
            }
            if fm.fileExists(atPath: cursor.path) {
                let resolvedStep = cursor.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolvedStep.hasPrefix(rootPrefix) else {
                    throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
                }
            }
        }

        let finalPath = cursor.resolvingSymlinksInPath().standardizedFileURL.path
        guard finalPath.hasPrefix(rootPrefix) else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }
        return cursor
    }

    // MARK: - Formatting & Schema Helpers

    private static func looksBinary(_ data: Data) -> Bool {
        let sample = data.prefix(2048)
        guard !sample.isEmpty else { return false }
        var controlCount = 0
        for byte in sample {
            if byte == 0 { return true }
            if byte < 0x09 || (byte > 0x0D && byte < 0x20) {
                controlCount += 1
            }
        }
        return Double(controlCount) / Double(sample.count) > 0.15
    }

    private static func truncateCharacters(_ text: String, limit: Int) -> (String, Bool) {
        guard text.count > limit else { return (text, false) }
        return (String(text.prefix(limit)), true)
    }

    private static func scrubbedOutcome(_ text: String, isError: Bool = false) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(
            content: LCAgentKeychain.scrubSecrets(from: text),
            isError: isError
        )
    }

    private static func errorOutcome(_ message: String) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(
            content: LCAgentKeychain.scrubSecrets(from: message),
            isError: true
        )
    }

    private static func trimmedArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func nonEmptyArg(_ args: [String: LCJSONValue], _ key: String) -> String? {
        let val = trimmedArg(args, key)
        return val.isEmpty ? nil : val
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    private static func schema(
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

    private static func prop(_ type: String, _ description: String) -> LCJSONValue {
        .object([
            "type": .string(type),
            "description": .string(description)
        ])
    }

    private static func enumProp(_ values: [String], _ description: String) -> LCJSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(values.map { .string($0) }),
            "description": .string(description)
        ])
    }
}
