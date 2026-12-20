//
//  LCAgentExtendedDevTools+DebugFlexAndScript.swift
//  LiveContainerSwiftUI
//
//  Debug Studio rich FLEX UI/object/KVC/heap/notification/DB/FS handlers
//  and JIT-less JavaScriptCore live runtime scripting (`debug_script`).
//

import Foundation

extension LCAgentExtendedDevTools {
    // MARK: - 3b. Rich FLEX Runtime, Heap, Notifications, DB/FS Handlers

    private static func resolveHandleOrAddr(_ args: [String: LCJSONValue]) -> String {
        let primary = trimmedArg(args, "handle_or_addr")
        if !primary.isEmpty { return primary }
        let handle = trimmedArg(args, "handle")
        if !handle.isEmpty { return handle }
        return trimmedArg(args, "address")
    }

    private static func formatJSONValuePretty(_ value: LCJSONValue) -> String {
        let obj = value.toFoundationObject()
        if JSONSerialization.isValidJSONObject(obj),
           let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return compactJSONScalar(value)
    }

    private static func compactJSONScalar(_ value: LCJSONValue) -> String {
        switch value {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d):
            if d.rounded() == d, d >= Double(Int64.min), d <= Double(Int64.max) {
                return String(Int64(d))
            }
            return String(d)
        case .bool(let b): return b ? "true" : "false"
        case .null: return "null"
        case .array(let arr):
            return "[" + arr.map { compactJSONScalar($0) }.joined(separator: ", ") + "]"
        case .object(let dict):
            let pairs = dict.keys.sorted().map { "\($0)=\(compactJSONScalar(dict[$0] ?? .null))" }
            return "{" + pairs.joined(separator: ", ") + "}"
        }
    }

    private static func jsonFailureOutcomeIfNeeded(_ value: LCJSONValue, context: String) -> LCAgentToolExecutionOutcome? {
        guard let obj = value.objectValue else { return nil }
        if obj["ok"]?.boolValue == false {
            let err = obj["error"]?.stringValue
                ?? obj["message"]?.stringValue
                ?? "request failed"
            return scrubbedCappedOutcome("\(context): \(err)", isError: true)
        }
        if let err = obj["error"]?.stringValue, !err.isEmpty, obj["ok"] == nil {
            return scrubbedCappedOutcome("\(context): \(err)", isError: true)
        }
        return nil
    }

    @MainActor
    static func debugUITreeRich(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let maxDepth = min(max(1, args["max_depth"]?.intValue ?? 16), 32)
        do {
            let payload = try await manager.fetchRichViewHierarchy(maxDepth: maxDepth)
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Rich UI hierarchy failed") {
                return failure
            }
            let header = "Rich UI Hierarchy (maxDepth=\(maxDepth)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to fetch rich UI hierarchy: \(error.localizedDescription)")
        }
    }

    @MainActor
    static func debugObjectInspect(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let target = resolveHandleOrAddr(args)
        guard !target.isEmpty else {
            return errorOutcome("Missing required parameter 'handle_or_addr' (e.g. 'obj_12' or '0x...') for object_inspect.")
        }
        do {
            let payload = try await manager.inspectRuntimeObject(handleOrAddr: target)
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Object inspection failed for '\(target)'") {
                return failure
            }
            let header = "Runtime Object Inspection (\(target)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to inspect runtime object '\(target)': \(error.localizedDescription)")
        }
    }

    @MainActor
    static func debugObjectKVC(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let target = resolveHandleOrAddr(args)
        let keyPath = trimmedArg(args, "key_path")
        guard !target.isEmpty, !keyPath.isEmpty else {
            return errorOutcome("Missing required parameters 'handle_or_addr' and 'key_path' for object_kvc.")
        }
        do {
            let payload = try await manager.evaluateRuntimeKVC(handleOrAddr: target, keyPath: keyPath)
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "KVC read failed for '\(target).\(keyPath)'") {
                return failure
            }
            let header = "Runtime KVC (\(target).\(keyPath)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to evaluate KVC '\(keyPath)' on '\(target)': \(error.localizedDescription)")
        }
    }

    @MainActor
    static func debugHeapChoose(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let className = trimmedArg(args, "class_name")
        guard !className.isEmpty else {
            return errorOutcome("Missing required parameter 'class_name' for heap_choose.")
        }
        let includeSubclasses = args["include_subclasses"]?.boolValue ?? true
        let limit = min(max(1, args["limit"]?.intValue ?? 50), 200)
        do {
            let payload = try await manager.chooseHeapInstances(
                className: className,
                includeSubclasses: includeSubclasses,
                limit: limit
            )
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Heap choose failed for '\(className)'") {
                return failure
            }
            let header = "Heap Instances (class='\(className)', subclasses=\(includeSubclasses), limit=\(limit)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to search heap instances for '\(className)': \(error.localizedDescription)")
        }
    }

    @MainActor
    static func debugHeapSnapshot(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let appOnly = args["app_only"]?.boolValue ?? true
        let limit = min(max(1, args["limit"]?.intValue ?? 100), 500)
        do {
            let payload = try await manager.fetchHeapSnapshot(appOnly: appOnly, limit: limit)
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Heap snapshot failed") {
                return failure
            }
            let header = "Heap Snapshot (appOnly=\(appOnly), limit=\(limit)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to capture heap snapshot: \(error.localizedDescription)")
        }
    }

    @MainActor
    static func debugHeapRefs(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let target = resolveHandleOrAddr(args)
        guard !target.isEmpty else {
            return errorOutcome("Missing required parameter 'handle_or_addr' for heap_refs.")
        }
        let limit = min(max(1, args["limit"]?.intValue ?? 50), 200)
        do {
            let payload = try await manager.findHeapReferences(handleOrAddr: target, limit: limit)
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Heap references lookup failed for '\(target)'") {
                return failure
            }
            let header = "Heap References Retaining '\(target)' (limit=\(limit)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to find heap references for '\(target)': \(error.localizedDescription)")
        }
    }

    @MainActor
    static func debugNotificationObservers(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let appOnly = args["app_only"]?.boolValue ?? true
        let leakedOnly = args["leaked_only"]?.boolValue ?? false
        let limit = min(max(1, args["limit"]?.intValue ?? 100), 500)
        do {
            let payload = try await manager.fetchNotificationObservers(
                appOnly: appOnly,
                leakedOnly: leakedOnly,
                limit: limit
            )
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Notification observers inspection failed") {
                return failure
            }
            let header = "NSNotificationCenter Observers (appOnly=\(appOnly), leakedOnly=\(leakedOnly), limit=\(limit)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to inspect NSNotificationCenter observers: \(error.localizedDescription)")
        }
    }

    @MainActor
    static func debugDBList(manager: LCDebugStudioManager) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        do {
            let payload = try await manager.listRuntimeDatabases()
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Runtime database listing failed") {
                return failure
            }
            let header = "Live Sandbox SQLite / CoreData Databases:\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to list runtime databases: \(error.localizedDescription)")
        }
    }

    @MainActor
    static func debugDBQuery(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let path = trimmedArg(args, "path")
        let sql = trimmedArg(args, "sql")
        guard !path.isEmpty, !sql.isEmpty else {
            return errorOutcome("Missing required parameters 'path' and 'sql' for db_query.")
        }
        let maxRows = min(max(1, args["max_rows"]?.intValue ?? 100), 500)
        do {
            let payload = try await manager.queryRuntimeDatabase(path: path, sql: sql, maxRows: maxRows)
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "SQLite query failed") {
                return failure
            }
            let header = "Live SQLite Query (\(path), maxRows=\(maxRows)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to query runtime database '\(path)': \(error.localizedDescription)")
        }
    }

    @MainActor
    static func debugFSList(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let relPath = trimmedArg(args, "relative_path").isEmpty ? trimmedArg(args, "path") : trimmedArg(args, "relative_path")
        do {
            let payload = try await manager.listRuntimeSandboxFiles(relativePath: relPath)
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Sandbox directory listing failed") {
                return failure
            }
            let displayPath = relPath.isEmpty ? "/" : relPath
            let header = "Live Sandbox Files (\(displayPath)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to list live sandbox directory '\(relPath)': \(error.localizedDescription)")
        }
    }

    @MainActor
    static func debugFSRead(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let relPath = trimmedArg(args, "relative_path").isEmpty ? trimmedArg(args, "path") : trimmedArg(args, "relative_path")
        guard !relPath.isEmpty else {
            return errorOutcome("Missing required parameter 'relative_path' for fs_read.")
        }
        let maxBytes = min(max(256, args["max_bytes"]?.intValue ?? 32768), 65536)
        do {
            let payload = try await manager.readRuntimeSandboxFile(relativePath: relPath, maxBytes: maxBytes)
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Sandbox file read failed for '\(relPath)'") {
                return failure
            }
            let header = "Live Sandbox File (\(relPath), maxBytes=\(maxBytes)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload), maxBytes: max(maxOutputBytes, min(maxBytes, 40_960)))
        } catch {
            return errorOutcome("Failed to read live sandbox file '\(relPath)': \(error.localizedDescription)")
        }
    }

    // MARK: - 4. debug_script (JIT-Less JavaScriptCore Live Runtime Scripting)

    @MainActor
    static func executeDebugScript(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action' (eval, start, list, or stop).")
        }

        guard let manager = DataManager.shared.model.activeDebugManager else {
            return noDebugSessionOutcome
        }
        guard await ensureDebugConnected(manager) else {
            return notConnectedOutcome
        }

        switch action {
        case "eval":
            let source = args["source"]?.stringValue ?? ""
            guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return errorOutcome("Missing required parameter 'source' for debug_script action='eval'.")
            }
            let persistHooks = args["persist_hooks"]?.boolValue ?? false
            let timeoutSeconds = min(max(0.5, args["timeout_seconds"]?.doubleValue ?? 5.0), 30.0)
            do {
                let payload = try await manager.evaluateDebugScript(
                    source: source,
                    persistHooks: persistHooks,
                    timeoutSeconds: timeoutSeconds
                )
                let isErr = payload.objectValue?["ok"]?.boolValue == false
                let header = "JIT-Less JS Script Eval (persistHooks=\(persistHooks), timeout=\(timeoutSeconds)s):\n"
                return scrubbedCappedOutcome(header + formatJSONValuePretty(payload), isError: isErr)
            } catch {
                return errorOutcome("Failed to evaluate debug script: \(error.localizedDescription)")
            }

        case "start":
            let source = args["source"]?.stringValue ?? ""
            guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return errorOutcome("Missing required parameter 'source' for debug_script action='start'.")
            }
            let timeoutSeconds = min(max(0.5, args["timeout_seconds"]?.doubleValue ?? 5.0), 30.0)
            do {
                let payload = try await manager.startDebugScript(
                    source: source,
                    timeoutSeconds: timeoutSeconds
                )
                let isErr = payload.objectValue?["ok"]?.boolValue == false
                let header = "Started Persistent JIT-Less JS Script (timeout=\(timeoutSeconds)s):\n"
                return scrubbedCappedOutcome(header + formatJSONValuePretty(payload), isError: isErr)
            } catch {
                return errorOutcome("Failed to start persistent debug script: \(error.localizedDescription)")
            }

        case "list":
            do {
                let payload = try await manager.listDebugScripts()
                let isErr = payload.objectValue?["ok"]?.boolValue == false
                var text = "Active JIT-Less JS Scripts & Recent Logs:\n" + formatJSONValuePretty(payload)
                let sseEvents = manager.inspectorStore.scriptEvents
                if !sseEvents.isEmpty {
                    let recent = sseEvents.suffix(25)
                    let eventLines = recent.map { ev -> String in
                        let ts = LCDebugFormatting.formatTimestamp(ev.timestamp)
                        let tsPart = ts.isEmpty ? "" : "[\(ts)] "
                        let sid = (ev.scriptId?.isEmpty == false) ? "[\(ev.scriptId!)] " : ""
                        let detailPart = (ev.detail?.isEmpty == false) ? " — \(ev.detail!)" : ""
                        return "- \(tsPart)\(sid)[\(ev.level.uppercased())] \(ev.message)\(detailPart)"
                    }
                    text += "\n\nRecent Streamed Script Events (\(recent.count) of \(sseEvents.count)):\n" + eventLines.joined(separator: "\n")
                }
                return scrubbedCappedOutcome(text, isError: isErr)
            } catch {
                return errorOutcome("Failed to list debug scripts: \(error.localizedDescription)")
            }

        case "stop":
            let stopAll = args["stop_all"]?.boolValue ?? false
            let scriptId = trimmedArg(args, "script_id")
            guard stopAll || !scriptId.isEmpty else {
                return errorOutcome("Provide 'script_id' or pass stop_all=true for debug_script action='stop'.")
            }
            do {
                let payload = try await manager.stopDebugScript(
                    id: scriptId.isEmpty ? nil : scriptId,
                    stopAll: stopAll
                )
                let isErr = payload.objectValue?["ok"]?.boolValue == false
                let scope = stopAll ? "all scripts" : "script '\(scriptId)'"
                let header = "Stopped JIT-Less JS Script (\(scope)):\n"
                return scrubbedCappedOutcome(header + formatJSONValuePretty(payload), isError: isErr)
            } catch {
                return errorOutcome("Failed to stop debug script: \(error.localizedDescription)")
            }

        default:
            return errorOutcome("Unknown debug_script action '\(action)'. Allowed: eval, start, list, stop.")
        }
    }
}
