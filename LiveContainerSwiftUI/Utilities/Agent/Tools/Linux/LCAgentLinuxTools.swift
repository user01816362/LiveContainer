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
import SwiptermKit

enum LCAgentLinuxTools {
    static let maxExecOutputChars = 20_000
    static let maxGuestReadBytes = 512 * 1024
    static let defaultGuestReadBytes = 64 * 1024
    static let maxGuestWriteBytes = 4 * 1024 * 1024
    static let maxGitHubBodyChars = 24_000
    static let defaultExecTimeoutSeconds: TimeInterval = 60
    static let maxExecTimeoutSeconds: TimeInterval = 600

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
        description: "Manage LiveContainer's on-device Linux OS containers and Linux CLI Workspace: list installed systems, inspect the optional distro & preset catalog (Alpine & Debian recommended), discover available arm64 release tags with 'versions' (e.g. ubuntu 26.04), inspect runtime/network/mount/GitHub-bridge status, create & install a Linux OS (pass oci_reference for a specific version), update container settings (name, RAM, vCPU, default shell, active selection), start/stop/restart/delete containers, import/export OS archives, toggle host mounts (/mnt/projects, /mnt/shared, /mnt/dumps, /mnt/modules), manage port forwarding, set background keep-alive with 'keep_alive' (low-precision location or silent audio so forwarded ports stay reachable from Safari), inspect/update terminal preferences & Ghostty themes, manage quick command shortcuts, or open the Linux CLI Workspace UI.",
        inputSchema: schema(
            properties: [
                "action": enumProp(
                    [
                        "list",
                        "catalog",
                        "versions",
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
                        "keep_alive",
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
                "oci_reference": prop("string", "Optional OCI image reference for 'create' (required when distro='customOCI'; defaults to the distro's built-in OCI image). Use 'versions' to discover release tags such as docker.io/library/ubuntu:26.04."),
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
                "query": prop("string", "Optional search filter for 'list_themes' or 'versions' (e.g. '26')."),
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
                "keep_alive_method": enumProp(
                    ["off", "location", "silent_audio"],
                    "Background keep-alive mode for 'keep_alive': 'off', 'location' (low-precision), or 'silent_audio'."
                ),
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

    // MARK: - Resolution & Validation Helpers

    @MainActor
    static func resolveContainer(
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
    static func noContainerGuidance(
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

    static func parseDistroID(_ raw: String) -> LCLinuxDistroID? {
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

    static func parseSoftwarePreset(_ raw: String) -> LCLinuxSoftwarePreset? {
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

    static func isValidGuestPath(_ path: String) -> Bool {
        !path.isEmpty
            && path.hasPrefix("/")
            && !path.contains("\0")
            && !path.contains("\n")
            && !path.contains("\r")
    }

    static func parsePOSIXPermissions(_ raw: String) -> UInt32? {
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

    static func formatNetworkStatus(_ status: ContainerNetworkStatus?) -> String {
        guard let status else { return "offline" }
        return String(describing: status)
    }

    // MARK: - Sandbox Local Path Resolution (for import_archive)

    enum LocalPathResolution {
        case success(URL)
        case failure(LCAgentToolExecutionOutcome)
    }

    static func resolveAllowedLocalPath(_ rawPath: String) -> LocalPathResolution {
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

    static func looksBinary(_ data: Data) -> Bool {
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

    static func truncateCharacters(_ text: String, limit: Int) -> (String, Bool) {
        guard text.count > limit else { return (text, false) }
        return (String(text.prefix(limit)), true)
    }

    static func scrubbedOutcome(_ text: String, isError: Bool = false) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(
            content: LCAgentKeychain.scrubSecrets(from: text),
            isError: isError
        )
    }

    static func errorOutcome(_ message: String) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(
            content: LCAgentKeychain.scrubSecrets(from: message),
            isError: true
        )
    }

    static func trimmedArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func nonEmptyArg(_ args: [String: LCJSONValue], _ key: String) -> String? {
        let val = trimmedArg(args, key)
        return val.isEmpty ? nil : val
    }

    static func formatBytes(_ bytes: Int64) -> String {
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
