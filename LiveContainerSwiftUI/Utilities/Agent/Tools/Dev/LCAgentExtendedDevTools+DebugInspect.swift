//
//  LCAgentExtendedDevTools+DebugInspect.swift
//  LiveContainerSwiftUI
//
//  Debug Studio dispatcher, network inspection/replay/HAR/logs/events,
//  sandbox, flags, network settings, Mac LAN, JIT, and session control handlers.
//

import Foundation

extension LCAgentExtendedDevTools {
    // MARK: - 3. debug_inspect

    static let noDebugSessionOutcome = LCAgentToolExecutionOutcome(
        content: "No active Debug Studio session is open. Call open_app_debug_studio first.",
        isError: true
    )

    static let notConnectedOutcome = LCAgentToolExecutionOutcome(
        content: "Debug Studio is open, but not yet connected to the guest Debug Agent.",
        isError: true
    )

    @MainActor
    static func ensureDebugConnected(_ manager: LCDebugStudioManager) async -> Bool {
        if manager.isConnected {
            return true
        }
        if manager.isConnecting {
            return await manager.waitWhileConnecting(timeoutSeconds: 6.0)
        }
        return false
    }

    @MainActor
    static func executeDebugInspect(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action'.")
        }

        if action == "close" {
            return debugClose()
        }

        guard let manager = DataManager.shared.model.activeDebugManager else {
            return noDebugSessionOutcome
        }

        switch action {
        case "ui_tree_rich":
            return await debugUITreeRich(manager: manager, args: args)
        case "object_inspect":
            return await debugObjectInspect(manager: manager, args: args)
        case "object_kvc":
            return await debugObjectKVC(manager: manager, args: args)
        case "heap_choose":
            return await debugHeapChoose(manager: manager, args: args)
        case "heap_snapshot":
            return await debugHeapSnapshot(manager: manager, args: args)
        case "heap_refs":
            return await debugHeapRefs(manager: manager, args: args)
        case "notifications_observers":
            return await debugNotificationObservers(manager: manager, args: args)
        case "db_list":
            return await debugDBList(manager: manager)
        case "db_query":
            return await debugDBQuery(manager: manager, args: args)
        case "fs_list":
            return await debugFSList(manager: manager, args: args)
        case "fs_read":
            return await debugFSRead(manager: manager, args: args)
        case "network_body":
            return await debugNetworkBody(manager: manager, args: args)
        case "replay_network":
            return await debugReplayNetwork(manager: manager, args: args)
        case "export_har":
            return await debugExportHAR(manager: manager, args: args)
        case "export_logs":
            return debugExportLogs(manager: manager, args: args)
        case "events":
            return await debugEvents(manager: manager, args: args)
        case "dylibs":
            return await debugDylibs(manager: manager, args: args)
        case "objc_search":
            return await debugObjCSearch(manager: manager, args: args)
        case "objc_inspect":
            return await debugObjCInspect(manager: manager, args: args)
        case "trace_start":
            return await debugTraceStart(manager: manager, args: args)
        case "trace_stop":
            return await debugTraceStop(manager: manager, args: args)
        case "trace_read":
            return await debugTraceRead(manager: manager, args: args)
        case "mempeek":
            return await debugMemPeek(manager: manager, args: args)
        case "runtime_diag":
            return await debugRuntimeDiagnostics(manager: manager, args: args)
        case "sandbox":
            return await debugSandbox(manager: manager, args: args)
        case "frida_info":
            return await debugFridaInfo(manager: manager)
        case "toggle_xray":
            return await debugToggleFlag(
                manager: manager,
                args: args,
                label: "UI X-Ray",
                read: { $0.telemetryStore.isXRayEnabled },
                toggle: { await $0.toggleXRay() }
            )
        case "toggle_tap_inspect":
            return await debugToggleFlag(
                manager: manager,
                args: args,
                label: "Tap Inspect",
                read: { $0.telemetryStore.isTapInspectEnabled },
                toggle: { await $0.toggleTapInspect() }
            )
        case "toggle_notifications":
            return await debugToggleFlag(
                manager: manager,
                args: args,
                label: "Notification Monitor",
                read: { $0.telemetryStore.isNotificationMonitorEnabled },
                toggle: { await $0.toggleNotificationMonitor() }
            )
        case "memory_warning":
            return await debugMemoryWarning(manager: manager)
        case "clear":
            return await debugClear(manager: manager, args: args)
        case "network_settings":
            return await debugNetworkSettings(manager: manager, args: args)
        case "set_mac_lan":
            return await debugSetMacLAN(manager: manager, args: args)
        case "attach_jit":
            return await debugAttachJIT(manager: manager)
        default:
            return errorOutcome("Unknown debug_inspect action '\(action)'.")
        }
    }

    @MainActor
    private static func resolveNetworkTransaction(
        idQuery: String,
        in manager: LCDebugStudioManager
    ) -> Resolution<LCDebugNetworkEntry> {
        let all = manager.networkStore.transactions
        func recentSample() -> String {
            let sample = all.prefix(15).map { tx in
                let dur = LCDebugFormatting.formatDuration(tx.durationMs)
                return "- id=\(tx.id) | [\(tx.statusBadgeText)] \(tx.method) \(tx.url) (\(dur))"
            }
            if sample.isEmpty {
                return "No network transactions have been captured yet."
            }
            return "Recent transactions (newest first):\n" + sample.joined(separator: "\n")
        }

        guard !idQuery.isEmpty else {
            return .failure(scrubbedCappedOutcome(
                "Missing required parameter 'request_id'.\n\(recentSample())",
                isError: true
            ))
        }
        if let exact = all.first(where: { $0.id == idQuery }) {
            return .resolved(exact)
        }
        let ciExact = all.filter { $0.id.caseInsensitiveCompare(idQuery) == .orderedSame }
        if ciExact.count == 1 {
            return .resolved(ciExact[0])
        }
        let lower = idQuery.lowercased()
        let prefixMatches = all.filter { $0.id.lowercased().hasPrefix(lower) }
        if prefixMatches.count == 1 {
            return .resolved(prefixMatches[0])
        }
        if prefixMatches.count > 1 {
            let list = prefixMatches.prefix(10).map { "- id=\($0.id) | \($0.method) \($0.url)" }.joined(separator: "\n")
            return .failure(scrubbedCappedOutcome(
                "Ambiguous request_id prefix '\(idQuery)' matched \(prefixMatches.count) transactions:\n\(list)",
                isError: true
            ))
        }
        return .failure(scrubbedCappedOutcome(
            "Network transaction '\(idQuery)' not found.\n\(recentSample())",
            isError: true
        ))
    }

    @MainActor
    private static func debugNetworkBody(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }

        let requestId = trimmedArg(args, "request_id")
        let entry: LCDebugNetworkEntry
        switch resolveNetworkTransaction(idQuery: requestId, in: manager) {
        case .resolved(let tx): entry = tx
        case .failure(let err): return err
        }

        let part = trimmedArg(args, "part").lowercased()
        let includeRequest: Bool
        let includeResponse: Bool
        switch part {
        case "", "both":
            includeRequest = true
            includeResponse = true
        case "request":
            includeRequest = true
            includeResponse = false
        case "response":
            includeRequest = false
            includeResponse = true
        default:
            return errorOutcome("Invalid part '\(part)'. Allowed: both, request, response.")
        }

        let redact = args["redact"]?.boolValue ?? true
        let maxBytes = min(max(256, args["max_bytes"]?.intValue ?? defaultNetworkBodyBytes), maxNetworkBodyBytes)

        var reqPayload: LCDebugNetworkBodyPayload?
        var respPayload: LCDebugNetworkBodyPayload?
        if includeRequest && includeResponse {
            async let reqFetch = manager.fetchNetworkBody(id: entry.id, part: "request", redact: redact)
            async let respFetch = manager.fetchNetworkBody(id: entry.id, part: "response", redact: redact)
            reqPayload = await reqFetch
            respPayload = await respFetch
        } else if includeRequest {
            reqPayload = await manager.fetchNetworkBody(id: entry.id, part: "request", redact: redact)
        } else {
            respPayload = await manager.fetchNetworkBody(id: entry.id, part: "response", redact: redact)
        }

        var lines: [String] = [
            "Network Transaction: \(entry.id)",
            "- \(entry.method) \(entry.url)",
            "- status: \(entry.statusBadgeText) | duration: \(LCDebugFormatting.formatDuration(entry.durationMs)) | size: \(LCDebugFormatting.formatByteCount(entry.effectiveByteCount)) | source: \(entry.displaySource) | mime: \(entry.mimeType.isEmpty ? "-" : entry.mimeType)",
            "- redacted: \(redact)"
        ]
        if !entry.error.isEmpty {
            lines.append("- error: \(entry.error)")
        }

        let perBodyBudget = (includeRequest && includeResponse) ? max(256, maxBytes / 2) : maxBytes

        if includeRequest {
            let headers = reqPayload?.requestHeaders ?? entry.requestHeaders
            lines.append("")
            lines.append("Request Headers (\(headers.count)):")
            appendFormattedHeaders(headers, redact: redact, into: &lines)
            lines.append("")
            let byteCount = reqPayload?.byteCount ?? entry.requestBytes ?? 0
            lines.append("Request Body (\(LCDebugFormatting.formatByteCount(byteCount))):")
            lines.append(formatBodyPayload(reqPayload, fallbackPreview: entry.requestBodyPreview, budgetBytes: perBodyBudget))
        }

        if includeResponse {
            let headers = respPayload?.responseHeaders ?? entry.responseHeaders
            lines.append("")
            lines.append("Response Headers (\(headers.count)):")
            appendFormattedHeaders(headers, redact: redact, into: &lines)
            lines.append("")
            let byteCount = respPayload?.byteCount ?? entry.responseBytes ?? entry.bytes
            lines.append("Response Body (\(LCDebugFormatting.formatByteCount(byteCount))):")
            lines.append(formatBodyPayload(respPayload, fallbackPreview: entry.responseBodyPreview, budgetBytes: perBodyBudget))
        }

        return scrubbedCappedOutcome(lines.joined(separator: "\n"), maxBytes: maxBytes)
    }

    private static func appendFormattedHeaders(_ headers: [String: String], redact: Bool, into lines: inout [String]) {
        if headers.isEmpty {
            lines.append("  (none)")
            return
        }
        for pair in LCDebugFormatting.sortedHeaderPairs(headers) {
            let displayValue = (redact && sensitiveHeaderNames.contains(pair.key.lowercased()))
                ? "[REDACTED]"
                : pair.value
            lines.append("  \(pair.key): \(displayValue)")
        }
    }

    private static func formatBodyPayload(
        _ payload: LCDebugNetworkBodyPayload?,
        fallbackPreview: String,
        budgetBytes: Int
    ) -> String {
        guard let payload else {
            return fallbackPreview.isEmpty ? "(empty)" : truncateUTF8Bytes(fallbackPreview, maxBytes: budgetBytes)
        }
        if payload.isBinary || payload.isImage {
            var summary = "[\(payload.isImage ? "image" : "binary") payload, \(payload.byteCount) bytes, mime=\(payload.mimeType.isEmpty ? "unknown" : payload.mimeType)]"
            if !payload.hexPreview.isEmpty {
                summary += "\nHex preview:\n" + truncateUTF8Bytes(payload.hexPreview, maxBytes: min(2048, budgetBytes))
            }
            return summary
        }
        let body = payload.text.isEmpty ? fallbackPreview : payload.text
        if body.isEmpty {
            return "(empty)"
        }
        var formatted = truncateUTF8Bytes(body, maxBytes: budgetBytes)
        if payload.truncated && !formatted.contains("truncated") {
            formatted += "\n… [truncated by Debug Agent]"
        }
        return formatted
    }

    @MainActor
    private static func debugReplayNetwork(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }

        let requestId = trimmedArg(args, "request_id")
        let entry: LCDebugNetworkEntry
        switch resolveNetworkTransaction(idQuery: requestId, in: manager) {
        case .resolved(let tx): entry = tx
        case .failure(let err): return err
        }

        var requestBody = entry.requestBodyPreview
        if entry.hasRequestBody == true,
           let full = await manager.fetchNetworkBody(id: entry.id, part: "request", redact: false),
           !full.text.isEmpty {
            requestBody = full.text
        }

        let target = LCDebugNetworkReplayTarget(
            id: UUID().uuidString,
            transactionId: entry.id,
            method: entry.method,
            url: entry.url,
            headers: entry.requestHeaders,
            body: requestBody
        )
        let result = await manager.replayTransaction(target)
        var lines: [String] = [
            "Replayed network request '\(entry.id)' (\(entry.method) \(entry.url)):",
            "- ok: \(result.ok)"
        ]
        if let code = result.statusCode { lines.append("- status_code: \(code)") }
        if let dur = result.durationMs { lines.append("- duration_ms: \(dur)") }
        if let bytes = result.bytes { lines.append("- bytes: \(bytes)") }
        if let err = result.error, !err.isEmpty { lines.append("- error: \(err)") }
        return scrubbedCappedOutcome(lines.joined(separator: "\n"), isError: !result.ok)
    }

    @MainActor
    private static func debugExportHAR(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let redact = args["redact"]?.boolValue ?? true
        guard let url = await manager.exportHARFileURL(redact: redact) else {
            return errorOutcome("Failed to export HAR from Debug Agent.")
        }
        let size = formatBytes(fileByteSize(at: url))
        return LCAgentToolExecutionOutcome(
            content: "Exported HAR archive:\n- path: \(url.path)\n- size: \(size)\n- redacted: \(redact)"
        )
    }

    @MainActor
    private static func debugExportLogs(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) -> LCAgentToolExecutionOutcome {
        let level = trimmedArg(args, "level").lowercased()
        let allowedLevels: Set<String> = ["", "all", "error", "warning", "info", "debug", "fault"]
        guard allowedLevels.contains(level) else {
            return errorOutcome("Invalid level '\(level)'. Allowed: all, error, warning, info, debug, fault.")
        }

        if level.isEmpty || level == "all" {
            guard let url = manager.exportLogsFileURL() else {
                return errorOutcome("Failed to write console logs export file.")
            }
            let size = formatBytes(fileByteSize(at: url))
            return LCAgentToolExecutionOutcome(
                content: "Exported console logs:\n- path: \(url.path)\n- lines: \(manager.consoleStore.filteredLogs.count) (total_buffered: \(manager.consoleStore.totalCount))\n- size: \(size)"
            )
        }

        let filtered = manager.consoleStore.logs.filter { entry in
            if level == "error" {
                return entry.isErrorLike
            }
            return entry.effectiveLevel.lowercased() == level
        }
        let rawContent = filtered.map { entry in
            let stamp = LCDebugFormatting.formatTimestamp(entry.timestamp)
            let sub = (entry.subsystem?.isEmpty == false) ? ":\(entry.subsystem!)" : ""
            return "\(stamp.isEmpty ? "" : "[\(stamp)] ")[\(entry.stream.uppercased())\(sub)] \(entry.text)"
        }.joined(separator: "\n")
        let scrubbed = LCAgentKeychain.scrubSecrets(from: rawContent)

        do {
            let outURL = try lcExportArtifactFileURL(
                fileName: "LiveContainer-Logs-\(level)-\(Int(Date().timeIntervalSince1970)).log"
            )
            try scrubbed.write(to: outURL, atomically: true, encoding: .utf8)
            let size = formatBytes(fileByteSize(at: outURL))
            return LCAgentToolExecutionOutcome(
                content: "Exported filtered console logs (level=\(level)):\n- path: \(outURL.path)\n- lines: \(filtered.count)\n- size: \(size)"
            )
        } catch {
            return errorOutcome("Failed to write filtered logs file: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugEvents(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        if await ensureDebugConnected(manager) {
            await manager.loadEvents()
        }
        let kind = trimmedArg(args, "kind").lowercased()
        let query = trimmedArg(args, "query")
        let limit = min(max(1, args["limit"]?.intValue ?? 50), 200)

        let all = manager.inspectorStore.uiEvents
        let filtered = all.filter { ev in
            if !kind.isEmpty && kind != "all" && ev.kind.lowercased() != kind {
                return false
            }
            guard !query.isEmpty else { return true }
            return ev.title.localizedCaseInsensitiveContains(query)
                || ev.detail.localizedCaseInsensitiveContains(query)
                || ev.kind.localizedCaseInsensitiveContains(query)
                || ev.viewController.localizedCaseInsensitiveContains(query)
                || ev.target.localizedCaseInsensitiveContains(query)
        }

        let slice = Array(filtered.prefix(limit))
        if slice.isEmpty {
            return LCAgentToolExecutionOutcome(content: "No matching debug UI events (total buffered: \(all.count)).")
        }

        var lines: [String] = ["Debug UI Events (showing \(slice.count) of \(filtered.count), newest first, total=\(all.count)):"]
        for ev in slice {
            let ts = LCDebugFormatting.formatTimestamp(ev.timestamp)
            let tsPrefix = ts.isEmpty ? "" : "[\(ts)] "
            var row = "- \(tsPrefix)[\(ev.kind.uppercased())] \(ev.title)"
            if !ev.detail.isEmpty { row += " — \(ev.detail)" }
            if !ev.viewController.isEmpty { row += " | vc=\(ev.viewController)" }
            if !ev.target.isEmpty { row += " | target=\(ev.target)" }
            lines.append(row)
        }
        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func debugSandbox(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let pathFilter = trimmedArg(args, "path")
        let section = trimmedArg(args, "section").lowercased()
        let allowedSections: Set<String> = ["", "all", "files", "defaults", "keychain"]
        guard allowedSections.contains(section) else {
            return errorOutcome("Invalid section '\(section)'. Allowed: all, files, defaults, keychain.")
        }
        let limit = min(max(1, args["limit"]?.intValue ?? 150), 500)

        await manager.loadSandbox()
        guard let summary = manager.inspectorStore.sandboxSummary else {
            return errorOutcome("Failed to load sandbox snapshot from Debug Agent.")
        }

        let includeFiles = section.isEmpty || section == "all" || section == "files"
        let includeDefaults = section.isEmpty || section == "all" || section == "defaults"
        let includeKeychain = section.isEmpty || section == "all" || section == "keychain"

        var lines: [String] = [
            "Runtime Sandbox Snapshot (home=\(summary.home)):",
            "Note: /api/sandbox returns a top-level snapshot (Documents, Library/Preferences, Library/Caches, tmp); use app_list_files(scope: 'data') for arbitrary subdirectories."
        ]

        if includeFiles {
            let normalizedFilter = pathFilter.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let files = normalizedFilter.isEmpty
                ? summary.files
                : summary.files.filter { $0.path.localizedCaseInsensitiveContains(normalizedFilter) }
            lines.append("")
            lines.append("Files (showing \(min(files.count, limit)) of \(files.count), total=\(summary.files.count)):")
            if files.isEmpty {
                lines.append("  (none)")
            } else {
                for file in files.prefix(limit) {
                    lines.append("  - [\(file.type)] \(file.path) (\(formatBytes(file.size)))")
                }
            }
        }

        if includeDefaults {
            let keys = summary.sortedUserDefaultKeys
            lines.append("")
            lines.append("UserDefaults (showing \(min(keys.count, limit)) of \(keys.count)):")
            if keys.isEmpty {
                lines.append("  (none)")
            } else {
                for key in keys.prefix(limit) {
                    let val = summary.userDefaults[key] ?? ""
                    lines.append("  - \(key) = \(val)")
                }
            }
        }

        if includeKeychain {
            let items = summary.keychainItems
            lines.append("")
            lines.append("Keychain Items (metadata only; values redacted; showing \(min(items.count, limit)) of \(items.count)):")
            if items.isEmpty {
                lines.append("  (none)")
            } else {
                for item in items.prefix(limit) {
                    let byteLen = item.value.utf8.count
                    lines.append("  - service=\(item.service) | account=\(item.account) | group=\(item.accessGroup) | value=[REDACTED: \(byteLen) bytes]")
                }
            }
        }

        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func debugFridaInfo(manager: LCDebugStudioManager) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        await manager.loadFridaInfo()
        guard let info = manager.inspectorStore.fridaInfo else {
            return errorOutcome("Failed to load Frida/LLDB info from Debug Agent.")
        }

        let lines: [String] = [
            "Frida / LLDB Attach Info:",
            "- pid: \(info.pid)",
            "- bundle_id: \(info.bundleId)",
            "- executable_path: \(info.executablePath)",
            "- bundle_path: \(info.bundlePath)",
            "- is_jit: \(info.isJIT)",
            "- frida_gadget_loaded: \(info.fridaGadgetLoaded)",
            "- native_agent_active: \(info.nativeAgentActive.map(String.init) ?? "unknown")",
            "- frida_attach_cmd: \(info.fridaAttachCmd)",
            "- lldb_cmd: \(info.lldbCmd)",
            "- tip: \(info.fridaGadgetTip)"
        ]
        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func debugToggleFlag(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue],
        label: String,
        read: @MainActor (LCDebugStudioManager) -> Bool,
        toggle: @MainActor (LCDebugStudioManager) async -> Void
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        await manager.refreshStatusOnly()
        let current = read(manager)
        if let desired = args["enabled"]?.boolValue, current == desired {
            return LCAgentToolExecutionOutcome(
                content: "\(label) was already \(desired ? "enabled" : "disabled")."
            )
        }
        await toggle(manager)
        let after = read(manager)
        return LCAgentToolExecutionOutcome(
            content: "\(label) is now \(after ? "enabled" : "disabled")."
        )
    }

    @MainActor
    private static func debugMemoryWarning(manager: LCDebugStudioManager) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        await manager.simulateMemoryWarning()
        return LCAgentToolExecutionOutcome(content: "Sent simulated memory warning to the guest app.")
    }

    @MainActor
    private static func debugClear(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard isConfirmed(args) else {
            return confirmRequiredOutcome("clear")
        }
        let target = trimmedArg(args, "target").lowercased()
        switch target {
        case "logs":
            await manager.clearLogs()
            return LCAgentToolExecutionOutcome(content: "Cleared Debug Studio console logs.")
        case "network":
            await manager.clearNetwork(filteredOnly: false)
            return LCAgentToolExecutionOutcome(content: "Cleared Debug Studio network transactions.")
        case "events":
            await manager.clearUIEvents()
            return LCAgentToolExecutionOutcome(content: "Cleared Debug Studio UI events.")
        case "all":
            await manager.clearLogs()
            await manager.clearNetwork(filteredOnly: false)
            await manager.clearUIEvents()
            return LCAgentToolExecutionOutcome(content: "Cleared Debug Studio logs, network transactions, and UI events.")
        default:
            return errorOutcome("Missing or invalid 'target' for clear. Allowed: logs, network, events, all.")
        }
    }

    @MainActor
    private static func debugNetworkSettings(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        await manager.loadNetworkSettings()

        if let patch = args["network_settings"]?.objectValue, !patch.isEmpty {
            var next = manager.networkStore.settings
            var shouldUpdateCore = false
            var shouldClearExcluded = false
            var hostToAdd: String?
            var hostToRemove: String?
            var errors: [String] = []

            for key in patch.keys.sorted() {
                let val = patch[key]!
                switch key {
                case "paused":
                    guard let b = val.boolValue else {
                        errors.append("paused: expected boolean.")
                        continue
                    }
                    next.paused = b
                    shouldUpdateCore = true
                case "cache_media_bodies":
                    guard let b = val.boolValue else {
                        errors.append("cache_media_bodies: expected boolean.")
                        continue
                    }
                    next.cacheMediaBodies = b
                    shouldUpdateCore = true
                case "cache_limit_mb":
                    guard let n = val.intValue, n >= 1 else {
                        errors.append("cache_limit_mb: expected integer >= 1.")
                        continue
                    }
                    next.cacheLimitMB = n
                    shouldUpdateCore = true
                case "max_transactions":
                    guard let n = val.intValue, n >= 10 else {
                        errors.append("max_transactions: expected integer >= 10.")
                        continue
                    }
                    next.maxTransactions = n
                    shouldUpdateCore = true
                case "redact_sensitive":
                    guard let b = val.boolValue else {
                        errors.append("redact_sensitive: expected boolean.")
                        continue
                    }
                    next.redactSensitive = b
                    shouldUpdateCore = true
                case "excluded_hosts":
                    guard let arr = val.arrayValue else {
                        errors.append("excluded_hosts: expected array of strings.")
                        continue
                    }
                    var hosts: [String] = []
                    for item in arr {
                        guard let rawHost = item.stringValue else {
                            errors.append("excluded_hosts: all items must be strings.")
                            break
                        }
                        let cleaned = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if !cleaned.isEmpty {
                            hosts.append(cleaned)
                        }
                    }
                    next.excludedHosts = hosts
                    shouldUpdateCore = true
                case "clear_excluded_hosts":
                    guard let b = val.boolValue else {
                        errors.append("clear_excluded_hosts: expected boolean.")
                        continue
                    }
                    shouldClearExcluded = b
                case "add_excluded_host":
                    guard let s = val.stringValue else {
                        errors.append("add_excluded_host: expected string.")
                        continue
                    }
                    let cleaned = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty { hostToAdd = cleaned }
                case "remove_excluded_host":
                    guard let s = val.stringValue else {
                        errors.append("remove_excluded_host: expected string.")
                        continue
                    }
                    let cleaned = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty { hostToRemove = cleaned }
                default:
                    errors.append("\(key): unknown network_settings key.")
                }
            }

            guard errors.isEmpty else {
                return errorOutcome("Invalid network_settings:\n- " + errors.joined(separator: "\n- "))
            }

            if shouldUpdateCore {
                await manager.updateNetworkSettings(next)
            }
            if shouldClearExcluded {
                await manager.clearExcludedHosts()
            }
            if let hostToAdd {
                await manager.excludeHost(hostToAdd)
            }
            if let hostToRemove {
                await manager.removeExcludedHost(hostToRemove)
            }
        }

        let cfg = manager.networkStore.settings
        let lines: [String] = [
            "Debug Network Capture Settings:",
            "- paused: \(cfg.paused)",
            "- cache_media_bodies: \(cfg.cacheMediaBodies)",
            "- cache_limit_mb: \(cfg.cacheLimitMB)",
            "- max_transactions: \(cfg.maxTransactions)",
            "- redact_sensitive: \(cfg.redactSensitive)",
            "- excluded_hosts (\(cfg.excludedHosts.count)): \(cfg.excludedHosts.isEmpty ? "[]" : cfg.excludedHosts.joined(separator: ", "))"
        ]
        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func debugSetMacLAN(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        guard let enabled = args["enabled"]?.boolValue else {
            return errorOutcome("Missing required boolean parameter 'enabled' for set_mac_lan.")
        }

        await manager.setMacLAN(enabled: enabled)
        let t = manager.telemetryStore
        var lines: [String] = [
            "Mac LAN Debug Server: enabled=\(t.isMacLANEnabled)"
        ]
        if t.isMacLANEnabled && !t.lanIP.isEmpty && t.lanPort > 0 {
            lines.append("- endpoint: http://\(t.lanIP):\(t.lanPort)")
            lines.append("- auth_token_required: \(!t.authToken.isEmpty) (copy tokenized URL from Debug Studio UI bar)")
        }
        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func debugAttachJIT(manager: LCDebugStudioManager) async -> LCAgentToolExecutionOutcome {
        guard let appModel = DataManager.shared.model.activeDebugApp ?? LCLiveRuntimeSessionManager.shared.activeApp else {
            return errorOutcome("No active Debug Studio or Stage app model is available for JIT attach.")
        }
        await manager.attachJIT(for: appModel)
        let status = manager.jitStatusBanner ?? "JIT attach requested for '\(appModel.displayName)'."
        return scrubbedCappedOutcome(status)
    }

    @MainActor
    private static func debugClose() -> LCAgentToolExecutionOutcome {
        let model = DataManager.shared.model
        let runtimeSession = LCLiveRuntimeSessionManager.shared
        guard model.activeDebugApp != nil || model.activeDebugManager != nil || runtimeSession.managedDebugManager != nil else {
            return LCAgentToolExecutionOutcome(content: "No active Debug Studio session is open.")
        }
        let appName = model.activeDebugApp?.displayName ?? runtimeSession.activeAppName ?? "Debug Studio"
        runtimeSession.disconnectManagedDebugSession()
        model.activeDebugManager?.disconnect()
        model.activeDebugManager = nil
        model.activeDebugApp = nil
        return LCAgentToolExecutionOutcome(content: "Closed Debug Studio session for '\(appName)'.")
    }
}
