//
//  LCAgentLinuxTools+OSManage.swift
//  LiveContainerSwiftUI
//
//  Linux OS container lifecycle, distro catalog, preferences, themes, shortcuts,
//  archive import/export, and workspace management (`linux_os_manage`).
//

import Foundation
import GhosttyTheme
import SwiptermKit

extension LCAgentLinuxTools {
    // MARK: - 1. linux_os_manage

    @MainActor
    static func executeLinuxOSManage(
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

        case "versions":
            return await executeVersions(args: args)

        case "keep_alive":
            let method: LCLinuxBackgroundKeepAlive.Method
            let rawMethod = trimmedArg(args, "keep_alive_method")
            if !rawMethod.isEmpty, let parsed = LCLinuxBackgroundKeepAlive.Method(rawValue: rawMethod) {
                method = parsed
            } else if let enabled = args["enabled"]?.boolValue {
                method = enabled ? .location : .off
            } else {
                method = LCLinuxBackgroundKeepAlive.shared.isEnabled ? .off : .location
            }
            let status = manager.setBackgroundKeepAlive(method)
            return scrubbedOutcome("Linux background keep-alive: \(status)")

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
                let transportProto: ContainerPort.TransportProtocol = proto == "udp" ? .udp : .tcp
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
            return errorOutcome("Unknown linux_os_manage action '\(action)'. Allowed: list, catalog, versions, status, create, update_container, start, stop, restart, delete, import_archive, export_archive, mounts, ports, keep_alive, get_preferences, update_preferences, list_themes, manage_shortcuts, open_cli.")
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

    private static func executeVersions(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let distroRaw = trimmedArg(args, "distro")
        guard let distro = parseDistroID(distroRaw) else {
            return errorOutcome("Provide a valid 'distro' for 'versions'. Allowed: \(LCLinuxDistroID.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        guard LCLinuxRegistryCatalog.dockerHubRepository(for: distro) != nil else {
            return errorOutcome("Dynamic version listing is not available for '\(distro.rawValue)'; pass an explicit 'oci_reference' to 'create'.")
        }
        let query = trimmedArg(args, "query")
        let tags: [LCLinuxImageTag]
        do {
            tags = try await LCLinuxRegistryCatalog.fetchTags(for: distro, search: query)
        } catch {
            return errorOutcome("\(error.localizedDescription) You can still pass an 'oci_reference' directly.")
        }
        guard !tags.isEmpty else {
            return errorOutcome("No arm64 version tags found for '\(distro.rawValue)'\(query.isEmpty ? "" : " matching '\(query)'"). The registry may be unreachable or rate-limited; you can still pass an 'oci_reference' directly.")
        }
        var lines = ["Available arm64 versions for \(distro.displayName) (max 30 shown):"]
        for tag in tags.prefix(30) {
            let ref = LCLinuxRegistryCatalog.reference(distro: distro, tag: tag.name)
            let subtitle = tag.displaySubtitle.isEmpty ? "" : " [\(tag.displaySubtitle)]"
            lines.append("- \(tag.name): \(ref)\(subtitle)")
        }
        lines.append("Use linux_os_manage(action: 'create', distro: '\(distro.rawValue)', oci_reference: '<ref>') to install one.")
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
            "- background_keep_alive: \(LCLinuxBackgroundKeepAlive.shared.statusDescription)",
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
}
