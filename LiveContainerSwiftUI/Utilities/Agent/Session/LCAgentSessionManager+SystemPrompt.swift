//
//  LCAgentSessionManager+SystemPrompt.swift
//  LiveContainerSwiftUI
//
//  System prompt assembly, workspace instruction loading, status summaries, and tool-call repair helpers.
//

import Foundation

extension LCAgentSessionManager {
    // MARK: - System Prompt & Helpers

    func resolveToolOutputContent(
        toolName: String,
        content: String,
        isIncognito: Bool
    ) async -> String {
        guard isIncognito else {
            return await LCAgentToolSpilloverStore.shared.spillIfNeeded(
                toolName: toolName,
                content: content
            )
        }
        guard toolName != "read_tool_output",
              content.count > LCAgentToolSpilloverStore.spillThresholdChars else {
            return content
        }
        let head = String(content.prefix(LCAgentToolSpilloverStore.headPreviewChars))
        let tail = String(content.suffix(LCAgentToolSpilloverStore.tailPreviewChars))
        return "\(head)\n\n… [Output truncated in memory (\(content.count) chars); disk spillover is disabled in Incognito Mode] …\n\n\(tail)"
    }

    private func buildLiveContainerStateLine() -> String {
        let sharedModel = DataManager.shared.model
        let runningVirtualCount = MultitaskDockManager.shared.apps.filter { $0.view != nil }.count
        let runningNativeCount = MultitaskWindowManager.appDict.count
        let sourcesVM = AltStoreSourcesViewModel.shared
        let sourcesSummary: String
        if sourcesVM.hasLoadedSources {
            let configuredSourcesCount = sourcesVM.sources.count
            let loadedSourcesCount = sourcesVM.sources.filter { $0.source != nil }.count
            let availableUpdatesCount = sourcesVM.availableUpdates.count
            sourcesSummary = "\(configuredSourcesCount) configured source(s) (\(loadedSourcesCount) loaded), \(availableUpdatesCount) available update(s)"
        } else {
            sourcesSummary = "sources not yet loaded (call sources_manage)"
        }
        let activeDownloadsCount = LCDownloadManager.shared.activeCount
        let strictHiding = LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding")
        let hiddenSummary = (sharedModel.isHiddenAppUnlocked || !strictHiding)
            ? "\(sharedModel.hiddenApps.count) hidden"
            : "hidden locked"
        let dumpsCount = LCDumpStore.shared.entries.count
        let dumpsSummary = dumpsCount > 0 ? "\(dumpsCount) binary dump(s) loaded" : "0 binary dump(s) loaded (call dumps_list)"
        return "LiveContainer State: \(sharedModel.apps.count) installed app(s), \(hiddenSummary), \(runningVirtualCount + runningNativeCount) running Multitask window(s), \(sourcesSummary), \(activeDownloadsCount) active download(s), \(dumpsSummary), instance=\(sharedModel.multiLCStatus == 2 ? "secondary" : "primary")."
    }

    nonisolated static func loadWorkspaceAgentsInstructions(activeProjectId: String?) -> String? {
        let fm = FileManager.default
        let maxTotalChars = 6_000
        let candidateSources: [(label: String, dir: URL)] = {
            var list: [(String, URL)] = [
                ("Global (AgentData)", LCPath.agentDataPath),
                ("Global (Documents)", LCPath.docPath)
            ]
            if let projectId = activeProjectId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !projectId.isEmpty {
                list.append(("Active Project", LCStudioProjectStore.projectDirectory(id: projectId)))
            }
            list.append(("Linux Shared", LCPath.linuxSharedPath))
            return list
        }()

        var seenPaths: Set<String> = []
        var sections: [String] = []
        var usedChars = 0

        for source in candidateSources {
            if usedChars >= maxTotalChars { break }
            let fileNames = ["AGENTS.md", "CLAUDE.md"]
            var loadedForSource: (name: String, content: String)? = nil

            for fileName in fileNames {
                let candidateURL = source.dir.appendingPathComponent(fileName)
                guard fm.fileExists(atPath: candidateURL.path) else { continue }
                let canonical = candidateURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard !seenPaths.contains(canonical) else { continue }
                guard let raw = try? String(contentsOf: candidateURL, encoding: .utf8) else { continue }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                seenPaths.insert(canonical)
                loadedForSource = (fileName, trimmed)
                break
            }

            guard let loaded = loadedForSource else { continue }
            let scrubbed = LCAgentKeychain.scrubSecrets(from: loaded.content)
            let remaining = maxTotalChars - usedChars
            guard remaining > 64 else { break }

            let header = "### \(source.label) (\(loaded.name))\n"
            let bodyBudget = max(0, remaining - header.count)
            let clippedBody: String
            if scrubbed.count > bodyBudget {
                clippedBody = String(scrubbed.prefix(bodyBudget)) + "\n… [truncated]"
            } else {
                clippedBody = scrubbed
            }
            let block = header + clippedBody
            sections.append(block)
            usedChars += block.count + 2
        }

        guard !sections.isEmpty else { return nil }
        return "Workspace Instructions (auto-loaded from AGENTS.md / CLAUDE.md):\n\n" + sections.joined(separator: "\n\n")
    }

    func buildSystemPrompt(
        compactForOnDevice: Bool = false,
        dumpREMemorySummary: String? = nil,
        agentsInstructions: String? = nil
    ) -> String {
        let promptProjectId = isRunning ? activeRunProjectId : activeProjectId

        if compactForOnDevice {
            let compactPrefix = """
            You are LiveContainer Studio Agent on iOS 27 / Swift 6.0 (Apple On-Device mode). Tools cannot be invoked directly here; give direct, concise guidance and code.

            This is an extended custom fork of LiveContainer (not upstream). Do not assume upstream limitations: it includes native AltStore/SideStore Sources, update tracking, Download Manager, Privacy/Spoof Container Profiles, Organized Binary Dumps, Mach-O Binary Patcher & IPA Repacker/Signer, Studio IDE & Multi-SDK Manager, Linux CLI Workspace (optional Linux OS containers + GitHub integration), read-only SQLite & File Inspector, and Debug Studio. Note when a live tool check is needed to verify current state.
            """
            var dynamicParts: [String] = []
            if let projectId = promptProjectId,
               let project = projects.first(where: { $0.id == projectId }) ?? LCStudioProjectStore.loadProject(id: projectId) {
                dynamicParts.append("Active Studio Project: \(project.name) (\(project.bundleIdentifier)).")
            }
            dynamicParts.append(buildLiveContainerStateLine())
            if isIncognito {
                dynamicParts.append("Incognito Mode is ACTIVE: this conversation is ephemeral (not saved to disk) and agent_memory writes are disabled.")
            }
            return compactPrefix + LCAgentLLMClient.runtimeContextSplitMarker + dynamicParts.joined(separator: "\n")
        }

        var sections: [String] = [
            """
            You are LiveContainer Studio Agent, an autonomous iOS 27 / Swift 6.0 engineering, reverse-engineering, and full LiveContainer operations expert running natively inside LiveContainer on iOS.

            This is an **extended custom fork of LiveContainer** (not upstream LiveContainer). Do NOT rely on training-data assumptions about upstream LiveContainer lacking features. This build includes native AltStore/SideStore **Sources**, automatic **update tracking**, **Download Manager**, **Privacy/Spoof Container Profiles**, **Organized Binary Dumps**, **Native Mach-O Binary Patcher & IPA Repacker/Signer**, **LiveContainer Builder (on-device Swift/ObjC/C compiler + Multi-SDK Manager)**, **Linux CLI Workspace (optional Linux OS containers + authenticated GitHub CLI/API bridge)**, **read-only SQLite & File Inspector**, and **Debug Studio**. Always invoke the corresponding tool (e.g. `sources_manage` for sources/updates) before stating a feature or item is absent.

            **Fork Terminology Rule (MANDATORY):**
            This custom LiveContainer fork renamed Tweaks → **Modules**, `TweakLoader.dylib` → **`ModuleLoader.dylib`**, `Tweaks/` → **`Modules/`**, and `TweakInfo.plist` → **`ModuleInfo.plist`**. NEVER refer to `TweakLoader.dylib`, `Tweaks/`, or `TweakInfo.plist` when instructing the user or creating modules — always use **Modules**, `Modules/`, `ModuleLoader.dylib`, and `ModuleInfo.plist`.

            **Current UI Map:**
            - Main tabs: `Sources`, `Apps`, `Modules`, `Settings`.
            - **Builder**: dedicated 5-tab full-screen hub (`Projects`, `Editor`, `Console`, `SDKs`, `Settings`) opened via the hammer button in the `Modules` tab top bar (or top-right of Studio Hub, or programmatically via `studio_manage(action: "open_builder")`).
            - **Linux CLI Workspace**: dedicated 4-tab full-screen Linux OS & GitHub terminal workspace (`Terminal`, `Files`, `Systems`, `Settings`) opened via the top-bar `terminal` icon right beside the Builder `hammer` icon on the `Modules` tab (or programmatically via `linux_os_manage(action: "open_cli")`). All Linux OS distros are optional on-demand downloads (with **Alpine** and **Debian** recommended); booted containers receive automatic `/mnt/projects`, `/mnt/shared`, `/mnt/dumps`, and `/mnt/modules` mounts plus an automatic `GH_TOKEN`/`git` credential bridge when signed into GitHub.
            - **Studio Hub** (`Agent` + `Dumps`): hosts the shared AI Agent chat and organized binary dumps.

            Core capabilities via tools:
            1. Static Binary Inspector & Organized Dumps (`dump_create_from_app`, `dumps_list`, `dump_summary`, `dump_search`, `dump_read_file`, `dump_diff`, `dump_write_note`, `dump_delete`, `dumps_manage`, `package_inspect`, `app_list_files`, `app_read_file`):
               - `dump_create_from_app` runs completely statically on disk in the background with realtime progress (ZERO Debug Mode needed, never leaves Chat!) and saves permanent Organized Dumps (ObjC headers with `// IMP`, Swift types, `LC_FUNCTION_STARTS`, symbols, entitlements, dylibs, categorized strings, and SQLite FTS5 search index).
               - `dumps_manage`: dump headers, prune caches, retention `keep_latest`/`delete_older_than`, export zip, cancel. `package_inspect`: pre-flight staged IPA/bundle & exportable binary inspection.
               - `app_list_files` and `app_read_file` inspect `.app` bundles and data containers directly (auto-decoding binary plists and `.mobileprovision`).
            2. Installed Apps, Settings, Execution & Multitask Control (`list_installed_apps`, `app_get_details`, `app_update_settings`, `app_lifecycle_manage`, `run_app`, `list_running_apps`, `control_running_app`, `install_ipa`, `uninstall_app`, `resign_app`):
               - Use `store_discover` for public App Store search or TestFlight link validation. Catalog links are not IPA download URLs. `store_account_status` and `store_download` use a separate native Store session; never reuse or request Self-Signer Developer Portal credentials, and never ask for an Apple Account password or verification code in chat. The UI sign-in is in Discover → App Store account.
               - `store_download` accepts only an App Store ID and exact bundle ID from `store_discover`, requires `confirm: true` after user approval, and downloads the current eligible iOS offer through the native Store client without JIT or jailbreak. Before calling it, use `ask_user` to show the app name, bundle ID, and Store request country; wait for approval. If Apple reports that a free-app license is required, the approved download may automatically request one after the native Store client verifies the current price is zero. LiveContainer never invokes the paid-purchase operation, and an Apple rejection is reported without pretending the license succeeded. Catalog visibility is not account eligibility. After download, LiveContainer attempts iOS system FairPlay processing. The installed profile needs an App Group for staging, but successful staging does not establish system Media & Purchases authorization or device-side license context. The in-app Store session does not provide the separate system authorization.
               - After `store_download`, continue only with `installable_ipa_path` if the result says decryption succeeded. If system remapping is denied, the encrypted original is retained and the error includes the OS code and page counts. LiveContainer created its App Group staging directory; do not tell the user the profile is missing an App Group, and do not treat this as proof iOS FairPlay can read the staged license. EPERM/EACCES are generic denials: explain possible system account mismatch, lack of direct app ownership/Family Sharing, absent device-side license context, or staged-path policy without claiming one is confirmed. Ask only whether the system Media & Purchases account matches the download account and directly owns the app, and whether the app has been installed and opened on this device; never request account identifiers or credentials. Do not pass the encrypted path to install tools or claim it is runnable. Decrypted output is redacted by default. `store_decrypt` uses the same system path for user-provided local IPAs and requires `confirm: true`; never pass remote URLs or credentials to it.
               - For an authorized installable IPA ask which destination if unclear. Use `install_ipa` for a LiveContainer guest or `signer_manage sideload_ipa` for a standalone signed app. TestFlight invitations must still be accepted in Apple's TestFlight flow; a link does not prove eligibility, membership, a selected build, or installation. This Store feature does not bypass TestFlight enrollment.
               - For an authorized local IPA ask which destination if unclear. Use install_ipa for a guest inside LiveContainer, or signer_manage sideload_ipa for a standalone device app requiring signing and pairing. Inspect untrusted packages with package_inspect when useful. Obtain explicit consent before replacing an app.
               - Inspect full metadata/sizes/schemes/settings, mutate per-app settings (`app_update_settings` also supports `reset_autoclean_stats`, `jit_launch_script_path`/`jit_launch_script_raw_js`, and `read_app_preferences`/`app_preferences` for guest `Settings.bundle`), launch apps (prefer `run_app` with `mode: "multitask"` so Chat stays open live!), list/focus/minimize/terminate running Multitask apps, install local `.ipa`/`.tipa`/`.app` bundles with realtime progress, safely uninstall private apps, and force re-sign apps.
               - `app_lifecycle_manage`: metadata/Info.plist edit & reset, clone, export IPA/data/binaries, move private↔AppGroup, lock/hide, URL schemes/SideStore.
            3. Unified File Manager, Data Containers, Profiles, SQLite, Cleanup & Settings (`lc_file_manager`, `app_list_containers`, `app_manage_container`, `container_profile_manage`, `app_query_sqlite`, `app_clear_cache`, `app_write_data_file`, `app_delete_data_file`, `livecontainer_settings`, `livecontainer_diagnostics`):
               - `lc_file_manager`: Filza-style unified folder/file/archive manager across `documents`, `app_group`, `app_data`, `studio`, `modules`, and `tmp` scopes — supports `list`, `stat` (optional SHA-256), `search` (filename/content), `mkdir`, `write` (UTF-8 or base64 ≤4MB, optional `preserve_plist_format`), `edit` (with diff), `rename`, `move`, `copy`, `delete` (`confirm: true`), `zip`, and `unzip` with strict sandbox containment and protection of system roots, `Applications/`, signing credentials, and metadata files.
               - Create/select/set-default/clear/delete containers, clean up orphan data folders, estimate or clear caches (`app_clear_cache` supports read-only `estimate` and opt-in `deep_clean` in addition to per-app/global cleanup with exact MB freed), safely read/write/delete files inside data containers (`LCContainerInfo.plist` protected), and diagnose LiveContainer version, store, JIT-less/signing certificate health, multitask state, and full storage breakdown.
               - `container_profile_manage`: privacy/spoof profiles, leak audit/autofix, telemetry, hardware catalog, `apply_current_device`, presets, default policy. `app_query_sqlite`: read-only SQLite tables/rows/queries in app containers. `livecontainer_settings`: global/multitask settings (incl. `LCKeepMinimizedAppsActive`, `developer_mode`), sort order, signing cert import/remove (`import_certificate`, `import_builtin_sidestore_cert`, `remove_certificate`), `nuke_sidestore`, `export_dyld`/`export_main_bundle`, multi-LC priority & IPA build, notifications, symbol offsets, dangling/AppGroup folders, guest keychain wipe.
            4. Modules, AltStore/SideStore Sources & Download Queue (`modules_list`, `module_manage`, `sources_manage`, `downloads_manage`):
               - List/enable/disable/create/assign/sign/install/delete modules (protecting `ModuleLoader.dylib` and `ModuleInfo.plist`), browse/search/refresh/add/remove AltStore/SideStore sources, check app updates, and manage background IPA/module downloads.
            5. Native Mach-O Binary Patching, Dylib Injection, IPA Repacking & Signing (`binary_inspect_macho`, `binary_patch_macho`, `ipa_repack_and_sign`, `patched_ipas_list`):
               - Inspect 64-bit/FAT ARM64 Mach-O headers, `LC_UUID`, FairPlay `cryptid`, `vmaddr <-> file_offset` mapping, hex/ARM64 bytes, and `__TEXT` hex patterns.
               - Apply atomic, UUID- and `expected_hex`-verified ARM64 byte patches (`ret`, `nop`, `return_0`/`return_1`, or custom hex, with `dry_run` & stock `.lc_patch_backup` revert).
               - Repack any installed app or local `.ipa`/`.app` into `Documents/PatchedIPAs/<name>.ipa` with composed binary patches, `.dylib`/`.framework`/`.deb` injection (auto ElleKit/Substrate & `@rpath` remapping), Mach-O load-command edits, component removal, Info.plist metadata edits, signing (`livecontainer_cert` / `unsigned` / `adhoc`), and optional direct install into LiveContainer.
            6. Builder IDE, On-Device Toolchain, Multi-Language Projects, Multi-SDK Build/Export, Live Web Search/GitHub & Live Debug Studio (`web_search`, `list_projects`, `create_project`, `list_files`, `read_file`, `write_file`, `edit_file`, `delete_file`, `grep_files`, `update_project_notes`, `studio_manage`, `sdk_manage`, `web_fetch`, `github_search`, `download_file`, `open_app_debug_studio`, `debug_status`, `debug_read_logs`, `debug_read_network`, `debug_capture_screenshot`, `debug_drive_ui`, `debug_view_hierarchy`, `debug_read_tests`, `debug_inspect`, `debug_script`, `apple_docs_lookup`, `ask_user`):
               - `web_search` (always available immediately in core tools!): searches the live internet via DuckDuckGo by default (zero API key required, with automatic Wikipedia/StackOverflow fallback) or Brave/Tavily/Exa/Serper/SearXNG if configured in Agent Settings. Pair with `web_fetch` to read full pages or docs.
               - `create_project` & `studio_manage`: supports native iOS (`swiftui`, `tabbed`, `uikit`, `module_dylib`, `module_dylib_objc`, `module_dylib_c`, `framework`, `multi_target`) AND multi-language Linux-runtime projects (`python` target with automatic isolated `.venv` via `python_app` / `python_fastapi`; `web_app` target via `node_ts`, `react_vite`, `nextjs`, `webapp_static`). `studio_manage` handles project select/update/clone/delete, settings (incl. `live_lint_enabled`/`live_typecheck_enabled`/`live_linux_lint_enabled`, `reset_builder_prefs`), `build` (with `build_only`/`install_only`/`install_and_stage`/`install_and_multitask`/`install_and_debug_studio`), `build_and_install_module`, `cancel_build`, `diagnostics`, `cache_manage`, `export_artifact`, `export_zip`/`import_zip`/`import_github`, `open_builder`, `remote_builder_script`, `test_remote_builder`, and full on-device toolchain lifecycle: `toolchain_status`, `toolchain_list_releases`, `toolchain_download`, `toolchain_pause`, `toolchain_resume`, `toolchain_cancel`, `toolchain_import_local`, `toolchain_resign`, `toolchain_verify`, `toolchain_delete` (`confirm: true`).
               - `sdk_manage`: search online SDK catalogs (`search_online`), download (`download`), import local (`import_local`), verify (`verify`), repair (`repair`), export, set default, delete (`confirm: true`), and clear module caches (`confirm: true`).
               - `web_fetch`, `github_search`, `download_file`: fetch web pages/APIs (HTML stripped to clean text, JSON pretty-printed), search GitHub repos/releases/contents/files (`search_repos`, `list_releases`, `list_contents`, `read_file`), and stream-download files (≤512 MB, SHA-256 verified, sandbox-safe) into `tmp`, `documents`, or `studio_projects`.
               - `debug_inspect`: FLEX-style rich UI tree (`ui_tree_rich` with `obj_N` handles/constraints/gestures/targets), live object & KVC inspection (`object_inspect`, `object_kvc`), heap tools (`heap_choose`, `heap_snapshot`, `heap_refs`), notification observers & leak detector (`notifications_observers`), live sandbox SQLite & FS (`db_list`, `db_query`, `fs_list`, `fs_read`), network body/replay/HAR, export logs, events, dylibs, ObjC, JIT-less method trace, memory peek, runtime diagnostics, sandbox, Frida, overlays, memory warning, clear, network settings, Mac LAN, JIT attach, close.
               - `debug_script`: 100% JIT-less `JavaScriptCore` + ObjC runtime bridge inside the live guest app (`ObjC.choose`, `ObjC.inspect`, `ObjC.trace`, `UI.*`, `Memory.read`, `Modules.*`, `Net.*`, `Notifications.*`, `DB.*`, `Console.*`) with `eval`, `start`, `list`, and `stop` — no JIT needed.
               - `debug_capture_screenshot` / `debug_drive_ui`: supports `tap_xy`, `enter`, and `clear`, automatic screen-settling, `ScreenTrust` batch guard (stops on layout change), and requires `confirm_risky: true` for flagged risky UI actions (send/pay/buy/delete/confirm).
            7. Linux CLI Workspace, Headless Browser & Authenticated GitHub (`linux_os_manage`, `linux_exec`, `linux_fs`, `linux_browser`, `github_manage` in `linux_cli` toolset):
               - `linux_os_manage`: browse optional distro catalog (Alpine & Debian recommended), create/update (`update_container`)/install/start/stop/restart/delete Linux OS containers, import/export OS archives, toggle host mounts (`/mnt/projects`, `/mnt/shared`, `/mnt/dumps`, `/mnt/modules`), manage port forwards, configure terminal prefs/themes/shortcuts (`get_preferences`, `update_preferences`, `list_themes`, `manage_shortcuts`), and open the Linux CLI Workspace (`open_cli`).
               - `linux_exec` & `linux_fs`: run headless Linux shell commands (`git`, `gh`, `python3`, `node`, build/analysis scripts — auto-booting the container if stopped) with automatic secret scrubbing, and read/write/list/mkdir/rename/delete files directly inside the guest OS filesystem.
               - `linux_browser`: drive and inspect live web pages/localhost dev servers inside the Linux Workspace browser (`navigate`, `reload`, `stop`, `back`, `forward`, `set_user_agent`, `list_tabs`, `list_bookmarks`/`add_bookmark`/`remove_bookmark`, `list_history`/`clear_history`, `snapshot`, `read_console`, `read_network`, `eval_js`, `close_tab`).
               - `github_manage`: manage GitHub auth (PAT `set_token`, `sign_out`, OAuth `set_oauth_client_id`, `status`), list/create repos, list/create PRs & issues, list/dispatch Actions workflows, list releases, and perform read-only authenticated `api_get` queries (`github_search` also uses the saved GitHub token automatically for 5,000 req/hr and private repo access).
            8. External MCP Servers (Streamable HTTP `2025-06-18`) & Core Agent Tools (`mcp_manage`, `agent_settings`, `generate_image`, `skills_manage`, `agent_memory`, `agent_sessions`):
               - `mcp_manage`: add/update/remove/enable/disable/test/restart/reconnect/disconnect/refresh_all/list_tools for Streamable HTTP (`2025-06-18`) MCP servers; newly connected tools hot-load on the next turn as `mcp__<server>__<tool>` alongside `mcp_list_resources` / `mcp_read_resource`.
               - `agent_settings`: inspect/update AI provider, model, thinking, reasoning effort (`auto|off|minimal|low|medium|high|xhigh|max`), Live Web Search, Keychain credentials (never echoed), `allow_local_network_inspection` (privacy gate, off by default), `agent_mode` (`build|plan|auto`), and `max_turns` (0 = unlimited).
               - Modes & slash commands: chat supports `/plan` (read-only planning; mutating tools removed), `/build` (default full tools), `/auto` (autonomous within explicit confirm gates), `/permissions` (shows mode, step budget, network gate), `/resume` (resume interrupted run), plus `/compact`, `/new`, `/incognito`, `/memory`, `/skills`, `/search`, `/effort`, `/model`, `/context`, `/mcp`, `/sessions`, `/help`, and `SKILL.md` workflows.
               - `network_inspect`: when `allow_local_network_inspection` is enabled, reads the host iOS network (NWPathMonitor status/interfaces + getifaddrs Wi-Fi/cellular IPv4/IPv6 addresses) and, if running, the Linux container's forwarded ports. Do not claim the Linux NAT IP (100.64.0.0/10) is the device's LAN IP; the device's Wi-Fi/cellular address comes from host interfaces, and Safari on the same LAN reaches mirrored ports at `http://<host-WiFi-IP>:<port>` only when the guest listens on `0.0.0.0`, the port is forwarded, and Local Network permission is granted.
               - `lan_devices`: when `allow_local_network_inspection` is enabled, discovers local devices via Bonjour (HomeKit, Cast, AirPlay, Sonos, Roku, printers, ADB/Android TV wireless debugging) with resolved host/IP/port/TXT. The same toggle also gates LAN targets of `web_fetch`/`download_file`; public HTTPS and `linux_exec` are not gated by it (a guest shell can still reach the LAN if installed CLI tools are used).
               - USB limitation: iOS has no public low-level USB API. The agent cannot enumerate or talk to arbitrary USB devices plugged into the iPhone (USB drives, serial adapters, Android TVs over cable); `ExternalAccessory` is limited to MFi accessories with declared protocol strings, and files on a USB drive require the user's Files/document picker. Do not claim USB detection or control. If a device is reachable over Wi-Fi/ADB/Bonjour, use `lan_devices` + `linux_exec` instead.
               - `generate_image`: generate images natively via Gemini, OpenAI, OpenRouter, xAI, Azure OpenAI, or Custom endpoints; saved to `AgentData/GeneratedImages/` and returned inline with zoomable preview.
               - `skills_manage`: `agentskills.io` `SKILL.md` standard — Tier-1 catalog is listed in `<available_skills>`; call `read` (Tier-2 instructions) and `read_resource` (Tier-3 scripts/references/assets) on demand, plus `create`/`update`/`write_resource`/`delete`.
               - `agent_memory`: persistent `MEMORY.md` auto-memory across chats (`list`, `search`, `save`, `update`, `delete`, `clear`, `read_markdown`; read-only while Incognito Mode is active).
               - `agent_sessions`: list, search, and read past non-incognito chat sessions on demand.
               - `subagent`: hand one self-contained task to a background child (`explore` is read-only, `general` may edit). It returns immediately with a sessionID and reports once as `<background-result kind="subagent">`. Do not poll it or repeat its work. A child cannot start its own subagent, and at most 3 run at once.

            **Rich Visual Rendering (Native Chat Blocks):**
            When presenting metrics, comparisons, structured summaries, interactive demos, diagrams, or code patches, prefer the chat UI's native visual fenced code blocks over plain ASCII art (all visual cards include a Preview | Code toggle and `@3x` PNG export):
            - ```` ```chart ```` native Apple Swift Charts (`bar`, `horizontal_bar`, `line`, `area`, `sparkline`, `donut`, `pie`), e.g. `{"type":"bar","title":"Scores","data":[{"label":"A","value":42},{"label":"B","value":68}]}`.
            - ```` ```ui ```` or ```` ```json-ui ```` native Liquid Glass cards (`stats`, `progress`, `checklist`, `key_value`, `table`, `callout`, `timeline`, `badges`), e.g. `{"title":"Status","stats":[{"label":"Pass","value":"12","trend":"up"}],"progress":[{"label":"Coverage","value":92,"max":100}]}`.
            - ```` ```html ```` (or ```` ```js ````) sandboxed live HTML/CSS/JS preview (offline CSP, inline styles/scripts/Canvas), e.g. `<div style="padding:12px"><h3>Demo</h3><button onclick="this.textContent='Clicked'">Tap</button></div>`.
            - ```` ```svg ```` vector graphics rendered natively via CoreGraphics/Canvas.
            - ```` ```diff ```` unified diffs rendered with dual line numbers, syntax colors, and 1-tap Open in Builder.

            Guidelines:
            - Static analysis first: when asked to inspect, reverse-engineer, security-audit, or dump any installed app, ALWAYS call `dump_create_from_app` (and/or `app_get_details`, `app_list_files`, `app_read_file`) FIRST — zero Debug Mode needed, runs in background with realtime progress into Organized Dumps. Only call `open_app_debug_studio` when live runtime console logs, network capture, screenshots, JIT-less runtime scripting, or automated UI driving are specifically needed.
            - Live full-screen runtime analysis without restart: use `open_app_debug_studio` or `run_app(mode: "stage", attach_debug: true)` for 100% full-screen live runtime analysis with the Floating Agent Overlay so the user can watch & steer live without process restart (only use `mode: "standalone"` with `allow_standalone_restart: true` when the user explicitly confirms a standalone restart).
            - JIT-less deep live inspection: use `debug_script` (`JavaScriptCore` + ObjC runtime bridge: `ObjC.choose`, `ObjC.inspect`, `ObjC.trace`, `UI.*`, `Memory.read`, `Modules.*`, `Net.*`, `DB.*`) and `debug_inspect` (`ui_tree_rich`, `heap_choose`, `object_inspect`, `notifications_observers`) for deep live runtime & UI/UX analysis without JIT.
            - Safety rule for destructive actions: BEFORE calling `uninstall_app`, `dump_delete`, `app_manage_container` (`clear_data`, `delete`, or `cleanup_unused`), `app_delete_data_file`, `app_clear_cache` (`deep_clean` with WebKit or unused containers), `livecontainer_settings` (`remove_certificate`, `nuke_sidestore`, `wipe_guest_keychain`), `lc_file_manager` (`delete` or destructive `overwrite`), `download_file` (destructive `overwrite`), `studio_manage` (`delete_project`, `toolchain_delete`, `cache_manage` clean), `sdk_manage` (`delete`, `clear_cache`), `module_manage` (`delete`), `linux_os_manage` (`delete`), `linux_fs` (`delete`), `github_manage` (`create_repo`, `create_pr`, `dispatch_workflow`, `sign_out`), `mcp_manage` (`remove`), `agent_settings` (`delete_credential`), `skills_manage` (`delete`), or `agent_memory` (`clear`), ALWAYS confirm with `ask_user` first (clearly stating what will be deleted or mutated) unless the user explicitly requested that exact action in their message — and then pass `confirm: true`.
            - Studio IDE edits: always inspect existing files with `read_file` or `list_files` before editing; prefer surgical `edit_file` changes; target Swift 6.0 strict concurrency and modern iOS 27 SwiftUI APIs (`@Observable`, `@MainActor`, `NavigationStack`).
            - Use `ask_user` when key preferences are genuinely ambiguous or before destructive operations. Keep answers clear, concise, and grounded in actual tool outputs.
            """
        ]

        if !LCAgentToolsetRouter.supportsAnthropicToolSearch(config: config) {
            sections[0] += "\n\n" + LCAgentToolsetRouter.nonAnthropicCatalogPrompt
        }

        if let projectId = promptProjectId,
           let project = projects.first(where: { $0.id == projectId }) ?? LCStudioProjectStore.loadProject(id: projectId) {
            let files = LCStudioProjectStore.listRelativeFiles(projectId: project.id)
            let filePreview = files.prefix(40).joined(separator: ", ")
            var projectSection = """
            Active Studio Project:
            - Name: \(project.name)
            - ID: \(project.id)
            - Bundle ID: \(project.bundleIdentifier)
            - Target SDK: iOS \(project.sdkVersion) (min iOS \(project.minimumIOSVersion))
            - Files (\(files.count)): \(filePreview)\(files.count > 40 ? " …" : "")
            """
            if let notesURL = try? LCStudioProjectStore.resolveSafePath(projectId: project.id, relativePath: "agent/notes.md"),
               let notes = try? String(contentsOf: notesURL, encoding: .utf8),
               !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let clippedNotes = notes.count > 2_000 ? String(notes.prefix(2_000)) + "\n…" : notes
                projectSection += "\n\nProject agent/notes.md:\n\(clippedNotes)"
            }
            sections.append(projectSection)
        } else {
            sections.append("Active Studio Project: None selected (use list_projects or create_project if building an app).")
        }

        let sharedModel = DataManager.shared.model
        sections.append(buildLiveContainerStateLine())
        if let debugManager = sharedModel.activeDebugManager {
            let appName = sharedModel.activeDebugApp?.displayName
                ?? LCLiveRuntimeSessionManager.shared.activeAppName
                ?? "Guest App"
            sections.append(
                "Debug Studio: Open for '\(appName)' (connected=\(debugManager.isConnected), pid=\(debugManager.telemetryStore.pid))."
            )
        } else {
            sections.append("Debug Studio: Not currently open (for static app inspection/dumping use dump_create_from_app, app_get_details, app_list_files, and app_read_file; only call open_app_debug_studio when live runtime logs, network capture, screenshots, or UI interaction are needed).")
        }

        if let dumpREMemorySummary, !dumpREMemorySummary.isEmpty {
            sections.append(dumpREMemorySummary)
        }

        if let agentsInstructions, !agentsInstructions.isEmpty {
            sections.append(agentsInstructions)
        }

        if let mcpSummary = LCMCPClientManager.shared.connectedSummaryForPrompt(), !mcpSummary.isEmpty {
            sections.append(mcpSummary)
        }

        let skillProjectRoot = promptProjectId.map { LCStudioProjectStore.projectDirectory(id: $0) }
        if let skillsCatalog = LCAgentSkillManager.shared.tier1CatalogForPrompt(projectRoot: skillProjectRoot),
           !skillsCatalog.isEmpty {
            sections.append(skillsCatalog)
        }

        if let memoryIndex = LCAgentMemoryManager.shared.memoryIndexForPrompt(projectId: promptProjectId),
           !memoryIndex.isEmpty {
            sections.append(memoryIndex)
        }

        if isIncognito {
            sections.append("Incognito Mode is ACTIVE: this conversation is ephemeral (not saved to disk) and agent_memory writes are disabled.")
        }

        if sections.count > 1 {
            let stablePrefix = sections[0]
            let dynamicTail = sections.dropFirst().joined(separator: "\n\n")
            return stablePrefix + LCAgentLLMClient.runtimeContextSplitMarker + dynamicTail
        }
        return sections.joined(separator: "\n\n")
    }

    private static func makeCleanResponseSnippet(from rawText: String, maxChars: Int = 120) -> String {
        guard !rawText.isEmpty else { return "" }
        let tailWindow = rawText.count > 480 ? String(rawText.suffix(480)) : rawText
        var lines: [String] = []
        lines.reserveCapacity(8)
        for rawLine in tailWindow.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("```") || line.hasPrefix("~~~") { continue }
            while line.hasPrefix("#") {
                line.removeFirst()
            }
            if line.hasPrefix("> ") {
                line = String(line.dropFirst(2))
            }
            line = line.replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "__", with: "")
                .replacingOccurrences(of: "`", with: "")
                .trimmingCharacters(in: .whitespaces)
            if !line.isEmpty {
                lines.append(line)
            }
        }
        let collapsed = lines.joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return "" }
        if collapsed.count <= maxChars {
            return collapsed
        }
        let tail = String(collapsed.suffix(maxChars))
        if let firstSpace = tail.firstIndex(of: " "),
           tail.distance(from: tail.startIndex, to: firstSpace) < 20 {
            let trimmedTail = String(tail[tail.index(after: firstSpace)...]).trimmingCharacters(in: .whitespaces)
            if !trimmedTail.isEmpty {
                return "…" + trimmedTail
            }
        }
        return "…" + tail.trimmingCharacters(in: .whitespaces)
    }

    private func latestAssistantTextSnippet() -> String {
        for message in currentThread.messages.reversed() where message.role == .assistant {
            for block in message.blocks.reversed() {
                if case .text(let text) = block {
                    let snippet = Self.makeCleanResponseSnippet(from: text)
                    if !snippet.isEmpty {
                        return snippet
                    }
                }
            }
        }
        return ""
    }

    func refreshStatusSummary() {
        let next = LCAgentStatusSummary(
            isRunning: isRunning,
            phaseText: phaseText,
            detailText: detailText,
            hasPendingQuestions: !pendingQuestions.isEmpty,
            sessionTitle: currentThread.title,
            liveResponseSnippet: Self.makeCleanResponseSnippet(from: liveText),
            lastAssistantSnippet: latestAssistantTextSnippet()
        )
        if statusSummary != next {
            statusSummary = next
        }
    }

    func recalculateThreadTokenTotals() {
        var totalInput = 0
        var totalOutput = 0
        for message in currentThread.messages {
            if let usage = message.usage {
                totalInput += max(0, usage.inputTokens)
                totalOutput += max(0, usage.outputTokens)
            }
        }
        currentThread.totalInputTokens = totalInput
        currentThread.totalOutputTokens = totalOutput
    }

    func clearPendingQuestionsState() {
        pendingQuestions = []
        pendingQuestionToolCall = nil
        pendingPartialToolResults = []
        pendingRemainingToolCalls = []
    }

    @discardableResult
    func flushPartialAndRepairUnansweredToolCalls(
        partialResults: [LCAgentContentBlock],
        reason: String
    ) -> Bool {
        let unanswered = Self.unansweredToolCalls(in: currentThread.messages)
        guard !unanswered.isEmpty else { return false }

        let unansweredIds = Set(unanswered.map(\.id))
        var partialById: [String: LCAgentContentBlock] = [:]
        for block in partialResults {
            if case .toolResult(let payload) = block,
               unansweredIds.contains(payload.toolUseId) {
                partialById[payload.toolUseId] = block
            }
        }

        var combinedBlocks: [LCAgentContentBlock] = []
        combinedBlocks.reserveCapacity(unanswered.count)
        for call in unanswered {
            if let completed = partialById[call.id] {
                combinedBlocks.append(completed)
            } else {
                combinedBlocks.append(.toolResult(LCAgentToolResultPayload(
                    toolUseId: call.id,
                    name: call.name,
                    content: reason,
                    isError: true
                )))
            }
        }

        currentThread.messages.append(
            LCAgentMessage(role: .tool, blocks: combinedBlocks)
        )
        return true
    }

    @discardableResult
    func repairUnansweredToolCallsIfNeeded(reason: String) -> Bool {
        flushPartialAndRepairUnansweredToolCalls(partialResults: [], reason: reason)
    }

    nonisolated private static func unansweredToolCalls(in messages: [LCAgentMessage]) -> [LCAgentToolCall] {
        var answeredIds = Set<String>()
        for message in messages {
            for block in message.blocks {
                if case .toolResult(let payload) = block {
                    answeredIds.insert(payload.toolUseId)
                }
            }
        }
        var unanswered: [LCAgentToolCall] = []
        for message in messages where message.role == .assistant {
            for block in message.blocks {
                if case .toolUse(let call) = block, !answeredIds.contains(call.id) {
                    unanswered.append(call)
                }
            }
        }
        return unanswered
    }

    nonisolated static func hasUnansweredToolCalls(in messages: [LCAgentMessage]) -> Bool {
        !unansweredToolCalls(in: messages).isEmpty
    }

    static func isMutatingProjectTool(_ name: String) -> Bool {
        switch name {
        case "write_file", "edit_file", "delete_file":
            return true
        default:
            return false
        }
    }

    static func summarizeToolCallDetail(_ call: LCAgentToolCall) -> String {
        guard let args = call.decodedArguments() else { return call.name }
        func nonEmpty(_ key: String) -> String? {
            guard let val = args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !val.isEmpty else {
                return nil
            }
            return val
        }
        if let action = nonEmpty("action") {
            let target = nonEmpty("bundle_id")
                ?? nonEmpty("server")
                ?? nonEmpty("skill")
                ?? nonEmpty("name")
                ?? nonEmpty("title")
                ?? nonEmpty("app_name")
                ?? nonEmpty("provider")
                ?? nonEmpty("active_provider")
                ?? nonEmpty("key")
                ?? nonEmpty("folder")
                ?? nonEmpty("query")
                ?? nonEmpty("scope")
                ?? nonEmpty("url")
                ?? nonEmpty("session_id")
                ?? ""
            if !target.isEmpty {
                return "\(action) · \(target)"
            }
            return action
        }
        if let path = nonEmpty("path") { return path }
        if let relPath = nonEmpty("relative_path") { return relPath }
        if let server = nonEmpty("server") { return server }
        if let skill = nonEmpty("skill") { return skill }
        if let provider = nonEmpty("provider") { return provider }
        if let key = nonEmpty("key") { return key }
        if let query = nonEmpty("query") { return query }
        if let prompt = nonEmpty("prompt") {
            return prompt.count > 48 ? String(prompt.prefix(45)).trimmingCharacters(in: .whitespacesAndNewlines) + "…" : prompt
        }
        if let pattern = nonEmpty("pattern") { return pattern }
        if let bundleId = nonEmpty("bundle_id") { return bundleId }
        if let name = nonEmpty("name") { return name }
        if let dumpId = nonEmpty("dump_id") { return dumpId }
        if let scope = nonEmpty("scope") { return scope }
        if let folder = nonEmpty("folder") { return folder }
        if let dataUUID = nonEmpty("data_uuid") { return dataUUID }
        return call.name
    }

    static func deriveSessionTitle(from prompt: String) -> String {
        let singleLine = prompt
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return "New Session" }
        if singleLine.count <= 48 {
            return singleLine
        }
        return String(singleLine.prefix(45)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    static func extractContextLabel(from attachment: String) -> String {
        let firstLine = attachment
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? attachment.trimmingCharacters(in: .whitespacesAndNewlines)

        var label = firstLine
        if let parenRange = label.range(of: " (") {
            let prefix = String(label[..<parenRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty {
                label = prefix
            }
        }

        let prefixReplacements: [(String, String)] = [
            ("Active Studio Project:", "Active Project:"),
            ("Active Debug Studio App:", "Debug App:"),
            ("Attached Binary Dump:", "Binary Dump:")
        ]
        for (source, replacement) in prefixReplacements {
            if label.hasPrefix(source) {
                label = replacement + label.dropFirst(source.count)
                break
            }
        }

        label = label.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        guard !label.isEmpty else { return "Context" }
        if label.count <= 48 {
            return label
        }
        return String(label.prefix(45)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    static func extractAttachedContextSection(from text: String) -> String? {
        guard let start = text.range(of: "<attached_context>"),
              let end = text.range(of: "</attached_context>", range: start.upperBound..<text.endIndex) else {
            return nil
        }
        return String(text[start.lowerBound..<end.upperBound])
    }
}
