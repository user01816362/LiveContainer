//
//  LCAgentToolRegistry+DebugHandlers.swift
//  LiveContainerSwiftUI
//
//  Live LCDebugAgent runtime inspection, screenshot capture, UI automation, and test result handlers.
//

import Foundation

extension LCAgentToolRegistry {
    // MARK: - Live LCDebugAgent Runtime Tool Implementations

    private static let noDebugSessionError = LCAgentToolExecutionOutcome(
        content: "No active Debug Studio session is connected. Call open_app_debug_studio first (or open an app in Debug Studio) before calling debug_* tools.",
        isError: true
    )

    @MainActor
    static func executeDebugStatus() async -> LCAgentToolExecutionOutcome {
        guard let manager = DataManager.shared.model.activeDebugManager else {
            return noDebugSessionError
        }
        if manager.isConnected {
            await manager.refreshStatusOnly()
        }
        let t = manager.telemetryStore
        let appDesc: String
        if let app = DataManager.shared.model.activeDebugApp {
            appDesc = "\(app.displayName) (\(app.bundleIdentifier))"
        } else if let activeName = LCLiveRuntimeSessionManager.shared.activeAppName, !activeName.isEmpty {
            appDesc = activeName
        } else {
            appDesc = "Unknown"
        }

        let rawStatusLines: [String?] = [
            "Debug Studio Status:",
            "- app: \(appDesc)",
            "- connected: \(manager.isConnected) (connecting: \(manager.isConnecting))",
            manager.connectionError.map { "- connectionError: \($0)" },
            "- pid: \(t.pid)",
            "- localPort: \(t.localPort)",
            "- cpuPercent: \(String(format: "%.1f%%", t.cpuPercent))",
            "- memoryMB: \(String(format: "%.1f MB", t.memoryMB))",
            "- fps: \(t.fps)",
            "- threads: \(t.threadCount)",
            "- isJIT: \(t.isJIT)",
            "- consoleLogs: \(manager.consoleStore.totalCount) (errors: \(manager.consoleStore.errorCount))",
            "- networkRequests: \(manager.networkStore.totalCount) (errors: \(manager.networkStore.errorCount), inFlight: \(manager.networkStore.inFlightCount))",
            "- uiEvents: \(manager.inspectorStore.totalEventCount)"
        ]
        let statusLines = rawStatusLines.compactMap { $0 }

        return LCAgentToolExecutionOutcome(content: statusLines.joined(separator: "\n"))
    }

    static func executeDebugReadLogs(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let stream = (args["stream"]?.stringValue ?? "all").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let query = (args["query"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = min(max(1, args["limit"]?.intValue ?? 50), 100)

        return await MainActor.run {
            guard let manager = DataManager.shared.model.activeDebugManager else {
                return noDebugSessionError
            }
            let allLogs = manager.consoleStore.logs
            let filtered = allLogs.filter { entry in
                switch stream {
                case "", "all": break
                case "stdio":
                    guard entry.stream == "stdout" || entry.stream == "stderr" else { return false }
                case "nslog":
                    guard entry.stream == "nslog" else { return false }
                case "oslog":
                    guard entry.stream == "oslog" else { return false }
                case "webview", "web":
                    guard entry.stream == "webview" else { return false }
                case "errors", "error":
                    guard entry.isErrorLike else { return false }
                default:
                    guard entry.stream.lowercased() == stream else { return false }
                }
                guard !query.isEmpty else { return true }
                return entry.text.localizedCaseInsensitiveContains(query)
                    || entry.stream.localizedCaseInsensitiveContains(query)
                    || (entry.subsystem?.localizedCaseInsensitiveContains(query) ?? false)
                    || (entry.category?.localizedCaseInsensitiveContains(query) ?? false)
            }

            let recent = Array(filtered.suffix(limit))
            if recent.isEmpty {
                return LCAgentToolExecutionOutcome(
                    content: "No matching console logs (total buffered: \(allLogs.count), errors: \(manager.consoleStore.errorCount))."
                )
            }

            let lines = recent.map { entry -> String in
                let ts = LCDebugFormatting.formatTimestamp(entry.timestamp)
                let tsPrefix = ts.isEmpty ? "" : "[\(ts)] "
                let sub = (entry.subsystem?.isEmpty == false) ? ":\(entry.subsystem!)" : ""
                return "\(tsPrefix)[\(entry.stream.uppercased())/\(entry.effectiveLevel)\(sub)] \(entry.text)"
            }
            let header = "Showing \(recent.count) of \(filtered.count) matching log(s) (total buffered: \(allLogs.count)):"
            return LCAgentToolExecutionOutcome(content: truncateOutput(header + "\n" + lines.joined(separator: "\n")))
        }
    }

    static func executeDebugReadNetwork(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let hostFilter = (args["host"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let methodFilter = (args["method"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let statusFilter = (args["status"]?.stringValue ?? "all").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let query = (args["query"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = min(max(1, args["limit"]?.intValue ?? 30), 100)

        return await MainActor.run {
            guard let manager = DataManager.shared.model.activeDebugManager else {
                return noDebugSessionError
            }
            let allTx = manager.networkStore.transactions
            let filtered = allTx.filter { tx in
                if !hostFilter.isEmpty && !tx.resolvedHost.localizedCaseInsensitiveContains(hostFilter) {
                    return false
                }
                if !methodFilter.isEmpty && methodFilter != "ALL" && tx.method.uppercased() != methodFilter {
                    return false
                }
                switch statusFilter {
                case "", "all": break
                case "2xx":
                    guard (200...299).contains(tx.statusCode) else { return false }
                case "3xx":
                    guard (300...399).contains(tx.statusCode) else { return false }
                case "4xx":
                    guard (400...499).contains(tx.statusCode) else { return false }
                case "5xx":
                    guard (500...599).contains(tx.statusCode) else { return false }
                case "errors", "error":
                    guard tx.isFailure else { return false }
                case "inflight", "live":
                    guard tx.isInFlight else { return false }
                default:
                    if let exactCode = Int(statusFilter) {
                        guard tx.statusCode == exactCode else { return false }
                    }
                }
                guard !query.isEmpty else { return true }
                return tx.url.localizedCaseInsensitiveContains(query)
                    || tx.mimeType.localizedCaseInsensitiveContains(query)
                    || tx.displaySource.localizedCaseInsensitiveContains(query)
                    || (tx.graphQLOperation?.localizedCaseInsensitiveContains(query) ?? false)
            }

            let slice = Array(filtered.prefix(limit))
            if slice.isEmpty {
                return LCAgentToolExecutionOutcome(
                    content: "No matching network transactions (total captured: \(allTx.count), errors: \(manager.networkStore.errorCount))."
                )
            }

            let lines = slice.map { tx -> String in
                let dur = LCDebugFormatting.formatDuration(tx.durationMs)
                let size = LCDebugFormatting.formatByteCount(tx.effectiveByteCount)
                var row = "- id=\(tx.id) | [\(tx.statusBadgeText)] \(tx.method) \(tx.url) (\(dur), \(size), \(tx.displaySource)\(tx.shortMimeLabel.isEmpty ? "" : "/\(tx.shortMimeLabel)"))"
                if !tx.error.isEmpty {
                    row += " | error=\(tx.error)"
                } else if tx.isFailure && !tx.responseBodyPreview.isEmpty {
                    let preview = String(tx.responseBodyPreview.prefix(160)).replacingOccurrences(of: "\n", with: " ")
                    row += " | body=\(preview)"
                }
                return row
            }
            let header = "Showing \(slice.count) of \(filtered.count) matching transaction(s) (newest first, total captured: \(allTx.count)):"
            return LCAgentToolExecutionOutcome(content: truncateOutput(header + "\n" + lines.joined(separator: "\n")))
        }
    }

    @MainActor
    private static func activeModelCoordinates() -> LCAgentModelCoordinates {
        let config = LCAgentSessionManager.shared.config
        return LCAgentModelCoordinates.preferred(
            provider: config.activeProvider,
            modelId: config.selectedModelID
        )
    }

    private static func resolvedPointSize(for result: LCDebugScreenshotResult) -> (width: Double, height: Double) {
        let scale = (result.scale.isFinite && result.scale > 1.0) ? result.scale : 1.0
        let width: Double
        if let pointWidth = result.pointWidth, pointWidth.isFinite, pointWidth > 0 {
            width = pointWidth
        } else {
            width = max(0, Double(result.width) / scale)
        }
        let height: Double
        if let pointHeight = result.pointHeight, pointHeight.isFinite, pointHeight > 0 {
            height = pointHeight
        } else {
            height = max(0, Double(result.height) / scale)
        }
        return (width, height)
    }

    @MainActor
    static func executeDebugCaptureScreenshot(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let includeTree = args["include_tree"]?.boolValue ?? true
        let includeImage = args["include_image"]?.boolValue ?? true
        let rawFormat = (args["format"]?.stringValue ?? "jpeg")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let format = (rawFormat == "png") ? "png" : "jpeg"
        let rawMaxWidth = args["max_width"]?.intValue ?? 0
        let maxWidth = rawMaxWidth <= 0 ? 0 : min(max(240, rawMaxWidth), 1080)

        guard let manager = DataManager.shared.model.activeDebugManager else {
            return noDebugSessionError
        }
        let coords = activeModelCoordinates()
        let priorObservation = LCAgentLastObservationCache.get(for: manager)

        do {
            let result = try await manager.captureScreenshot(
                includeTree: includeTree,
                maxWidth: maxWidth,
                includeImage: includeImage,
                format: format,
                quality: 0.78
            )
            let rawSize = resolvedPointSize(for: result)
            let pointWidth = rawSize.width > 0 ? rawSize.width : (priorObservation?.pointWidth ?? 0)
            let pointHeight = rawSize.height > 0 ? rawSize.height : (priorObservation?.pointHeight ?? 0)
            let keyboardVisible = result.keyboardVisible == true

            if includeTree, let elements = result.elements {
                let observation = LCAgentScreenObservation(
                    elements: elements,
                    pointWidth: pointWidth,
                    pointHeight: pointHeight,
                    keyboardVisible: keyboardVisible
                )
                LCAgentLastObservationCache.record(observation, for: manager)
            }

            let resolvedMime: String
            if let mime = result.mimeType, !mime.isEmpty {
                resolvedMime = mime
            } else {
                resolvedMime = (format == "png") ? "image/png" : "image/jpeg"
            }

            var meta: [String] = ["ok=\(result.ok)"]
            if includeImage {
                meta.append("mime=\(resolvedMime)")
            }
            if pointWidth > 0, pointHeight > 0 {
                meta.append(String(format: "points=%.0fx%.0f", pointWidth, pointHeight))
            }
            if coords == .normalized1000, pointWidth > 0, pointHeight > 0 {
                meta.append("coords=0-1000")
            }
            if keyboardVisible {
                meta.append("keyboard=up")
            }

            let header: String
            if includeImage {
                header = "Captured screenshot: \(result.width)x\(result.height) @\(String(format: "%.1f", result.scale))x (\(meta.joined(separator: ", ")))."
            } else {
                header = "Captured UI tree (image omitted, \(meta.joined(separator: ", ")))."
            }
            var lines: [String] = [header]

            if let elements = result.elements, !elements.isEmpty {
                let elementLimit = 150
                lines.append("Accessibility elements (\(elements.count)):")
                lines.append(contentsOf: LCAgentElementFormatter.formatElements(
                    elements,
                    pointWidth: pointWidth,
                    pointHeight: pointHeight,
                    coordinates: coords,
                    limit: elementLimit
                ))
                if elements.count > elementLimit {
                    lines.append("… (\(elements.count - elementLimit) more elements omitted)")
                }
            }
            let base64 = (includeImage && !result.pngBase64.isEmpty) ? result.pngBase64 : nil
            let content = truncateOutput(LCAgentKeychain.scrubSecrets(from: lines.joined(separator: "\n")))
            return LCAgentToolExecutionOutcome(
                content: content,
                imageBase64: base64
            )
        } catch {
            return LCAgentToolExecutionOutcome(
                content: "Failed to capture screenshot: \(error.localizedDescription)",
                isError: true
            )
        }
    }

    @MainActor
    static func executeDebugDriveUI(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let rawSteps = args["steps"]?.arrayValue, !rawSteps.isEmpty else {
            return LCAgentToolExecutionOutcome(
                content: "Missing or empty required parameter 'steps'.",
                isError: true
            )
        }
        if rawSteps.count > 25 {
            return LCAgentToolExecutionOutcome(
                content: "Too many UI steps (\(rawSteps.count)); maximum is 25 steps per call.",
                isError: true
            )
        }

        let confirmRisky = args["confirm_risky"]?.boolValue ?? false
        let settle = args["settle"]?.boolValue ?? true
        let strictTrust = args["strict_trust"]?.boolValue ?? true

        guard let manager = DataManager.shared.model.activeDebugManager else {
            return noDebugSessionError
        }
        let coords = activeModelCoordinates()
        let cachedObservation = LCAgentLastObservationCache.get(for: manager)
        let knownPointWidth = cachedObservation?.pointWidth ?? 0
        let knownPointHeight = cachedObservation?.pointHeight ?? 0

        let allowedActions: Set<String> = ["tap", "tap_xy", "scroll", "type", "enter", "back", "wait"]
        var parsedSteps: [LCDebugDriveStep] = []
        parsedSteps.reserveCapacity(rawSteps.count)

        for (idx, stepValue) in rawSteps.enumerated() {
            guard let obj = stepValue.objectValue,
                  let action = obj["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  allowedActions.contains(action) else {
                return LCAgentToolExecutionOutcome(
                    content: "Step \(idx) has an invalid or missing 'action' (allowed: tap, tap_xy, scroll, type, enter, back, wait).",
                    isError: true
                )
            }
            let ms = obj["ms"]?.intValue.map { min(max(0, $0), 10_000) }
            let clear = obj["clear"]?.boolValue
            var screenX: Double? = nil
            var screenY: Double? = nil

            if action == "tap_xy" {
                guard let rawX = obj["x"]?.doubleValue,
                      let rawY = obj["y"]?.doubleValue,
                      rawX.isFinite,
                      rawY.isFinite else {
                    return LCAgentToolExecutionOutcome(
                        content: "Step \(idx) ('tap_xy') requires finite numeric 'x' and 'y' coordinates.",
                        isError: true
                    )
                }
                if knownPointWidth > 0, knownPointHeight > 0 {
                    let converted = coords.toScreen(x: rawX, y: rawY, width: knownPointWidth, height: knownPointHeight)
                    screenX = converted.0
                    screenY = converted.1
                } else {
                    screenX = rawX
                    screenY = rawY
                }
            } else if let rawX = obj["x"]?.doubleValue,
                      let rawY = obj["y"]?.doubleValue,
                      rawX.isFinite,
                      rawY.isFinite {
                if knownPointWidth > 0, knownPointHeight > 0 {
                    let converted = coords.toScreen(x: rawX, y: rawY, width: knownPointWidth, height: knownPointHeight)
                    screenX = converted.0
                    screenY = converted.1
                } else {
                    screenX = rawX
                    screenY = rawY
                }
            }

            parsedSteps.append(LCDebugDriveStep(
                action: action,
                index: obj["index"]?.intValue,
                label: obj["label"]?.stringValue,
                text: obj["text"]?.stringValue,
                direction: obj["direction"]?.stringValue,
                ms: ms,
                clear: clear,
                x: screenX,
                y: screenY
            ))
        }

        var trustedSteps: [LCDebugDriveStep] = []
        var trustDroppedCount = 0
        if strictTrust, let cachedObservation {
            var trust: LCAgentScreenTrust = .asObserved
            for (idx, step) in parsedSteps.enumerated() {
                if idx == 0 || trust.permits(step) {
                    trustedSteps.append(step)
                    trust = trust.after(step, in: cachedObservation)
                } else {
                    trustDroppedCount = parsedSteps.count - idx
                    break
                }
            }
        } else {
            trustedSteps = parsedSteps
        }

        var blockedRiskIndex: Int? = nil
        var blockedRiskReason: String? = nil
        if !confirmRisky {
            for (idx, step) in trustedSteps.enumerated() {
                if let reason = LCAgentUIRiskGate.riskReason(for: step, in: cachedObservation) {
                    blockedRiskIndex = idx
                    blockedRiskReason = reason
                    break
                }
            }
        }

        if let riskIdx = blockedRiskIndex, let riskReason = blockedRiskReason, riskIdx == 0 {
            let step = trustedSteps[0]
            let message = "Blocked by RiskGate at step #0 (\(step.action)): \(riskReason). "
                + "No steps were executed (\(parsedSteps.count) step(s) skipped). "
                + "Confirm this action with the user via ask_user, then re-call debug_drive_ui with confirm_risky: true."
            return LCAgentToolExecutionOutcome(
                content: LCAgentKeychain.scrubSecrets(from: message),
                isError: true
            )
        }

        let stepsToRun: [LCDebugDriveStep]
        if let riskIdx = blockedRiskIndex {
            stepsToRun = Array(trustedSteps.prefix(riskIdx))
        } else {
            stepsToRun = trustedSteps
        }

        do {
            let result = try await manager.driveUI(steps: stepsToRun)
            let didRunNonWait = result.results.contains { $0.ok && $0.action.lowercased() != "wait" }

            var settledResult: LCDebugScreenshotResult? = nil
            if settle && didRunNonWait {
                settledResult = await LCAgentScreenSettling.waitUntilSettled(manager: manager)
            }

            let finalElements = settledResult?.elements ?? result.elements
            let finalKeyboardVisible = settledResult?.keyboardVisible ?? result.keyboardVisible ?? false
            let settledSize = settledResult.map { resolvedPointSize(for: $0) }
            let finalPointWidth: Double
            if let settledSize, settledSize.width > 0 {
                finalPointWidth = settledSize.width
            } else {
                finalPointWidth = knownPointWidth
            }
            let finalPointHeight: Double
            if let settledSize, settledSize.height > 0 {
                finalPointHeight = settledSize.height
            } else {
                finalPointHeight = knownPointHeight
            }

            if let finalElements {
                let updatedObservation = LCAgentScreenObservation(
                    elements: finalElements,
                    pointWidth: finalPointWidth,
                    pointHeight: finalPointHeight,
                    keyboardVisible: finalKeyboardVisible
                )
                LCAgentLastObservationCache.record(updatedObservation, for: manager)
            }

            var headerMeta: [String] = [
                "ok=\(result.ok)",
                "executed=\(result.results.count)/\(parsedSteps.count)"
            ]
            if settledResult?.elements != nil {
                headerMeta.append("settled=true")
            }
            if finalKeyboardVisible {
                headerMeta.append("keyboard=up")
            }
            if coords == .normalized1000, finalPointWidth > 0, finalPointHeight > 0 {
                headerMeta.append("coords=0-1000")
            }

            var lines: [String] = ["UI driver completed (\(headerMeta.joined(separator: ", "))):"]
            for stepResult in result.results {
                let status = stepResult.ok ? "OK" : "FAIL"
                let detail = (stepResult.detail?.isEmpty == false) ? " — \(stepResult.detail!)" : ""
                lines.append("  #\(stepResult.index) [\(status)] \(stepResult.action)\(detail)")
            }

            if let riskIdx = blockedRiskIndex, let riskReason = blockedRiskReason {
                let step = trustedSteps[riskIdx]
                let skippedCount = parsedSteps.count - riskIdx
                lines.append(
                    "Blocked by RiskGate at step #\(riskIdx) (\(step.action)): \(riskReason). "
                    + "Stopped before executing \(skippedCount) remaining step(s). "
                    + "Do not repeat already-succeeded steps above; confirm with the user via ask_user, then re-call debug_drive_ui with the remaining step(s) and confirm_risky: true."
                )
                if trustDroppedCount > 0 {
                    lines.append("Note: ScreenTrust also deferred \(trustDroppedCount) step(s) starting at #\(trustedSteps.count).")
                }
            } else if trustDroppedCount > 0 {
                lines.append(
                    "Stopped by ScreenTrust after \(trustedSteps.count) step(s); skipped \(trustDroppedCount) remaining step(s) starting at #\(trustedSteps.count) "
                    + "because the preceding action may have changed screen layout. Inspect the updated elements below and continue (or pass strict_trust: false)."
                )
            }

            if let elements = finalElements, !elements.isEmpty {
                let elementLimit = 120
                lines.append("Updated accessibility elements (\(elements.count)):")
                let formatted = LCAgentElementFormatter.formatElements(
                    elements,
                    pointWidth: finalPointWidth,
                    pointHeight: finalPointHeight,
                    coordinates: coords,
                    limit: elementLimit
                )
                for line in formatted {
                    lines.append("  \(line)")
                }
                if elements.count > elementLimit {
                    lines.append("  … (\(elements.count - elementLimit) more elements omitted)")
                }
            }

            let content = truncateOutput(LCAgentKeychain.scrubSecrets(from: lines.joined(separator: "\n")))
            return LCAgentToolExecutionOutcome(
                content: content,
                isError: !result.ok || blockedRiskReason != nil
            )
        } catch {
            return LCAgentToolExecutionOutcome(
                content: "Failed to drive UI: \(error.localizedDescription)",
                isError: true
            )
        }
    }

    @MainActor
    static func executeDebugViewHierarchy(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let maxDepth = min(max(1, args["max_depth"]?.intValue ?? 8), 20)
        let includeHidden = args["include_hidden"]?.boolValue ?? false

        guard let manager = DataManager.shared.model.activeDebugManager else {
            return noDebugSessionError
        }
        guard manager.isConnected else {
            return LCAgentToolExecutionOutcome(
                content: "Debug Studio is not yet connected to the guest Debug Agent.",
                isError: true
            )
        }
        await manager.loadHierarchy()

        let windows = manager.inspectorStore.hierarchyWindows
        if windows.isEmpty {
            let rawText = manager.inspectorStore.hierarchyText
            if rawText.isEmpty {
                return LCAgentToolExecutionOutcome(content: "View hierarchy is empty.", isError: true)
            }
            return LCAgentToolExecutionOutcome(content: truncateOutput(rawText, limit: 16_000))
        }

        var lines: [String] = ["View Hierarchy (\(windows.count) window(s)):"]
        var nodeBudget = 300

        func renderNode(_ node: LCDebugHierarchyNode, depth: Int) {
            guard nodeBudget > 0 else { return }
            if !includeHidden && node.isHidden { return }
            let indent = String(repeating: "  ", count: depth)
            var desc = "\(indent)- \(node.className)"
            if !node.frame.isEmpty { desc += " \(node.frame)" }
            if let vc = node.viewController, !vc.isEmpty { desc += " [VC: \(vc)]" }
            if let aid = node.accessibilityId, !aid.isEmpty { desc += " (id=\(aid))" }
            if node.isHidden { desc += " [hidden]" }
            else if node.alpha < 0.99 { desc += String(format: " [alpha=%.2f]", node.alpha) }
            lines.append(desc)
            nodeBudget -= 1

            if depth < maxDepth {
                for child in node.children {
                    renderNode(child, depth: depth + 1)
                    if nodeBudget <= 0 { break }
                }
            } else if !node.children.isEmpty {
                lines.append("\(indent)  … (\(node.children.count) child view(s) deeper than max_depth=\(maxDepth))")
            }
        }

        for window in windows {
            let keyTag = window.isKeyWindow ? " [KEY]" : ""
            lines.append("Window: \(window.windowClass)\(keyTag) frame=\(window.frame) rootVC=\(window.rootViewController)")
            if let rootNode = window.rootNode {
                renderNode(rootNode, depth: 1)
            }
        }

        if nodeBudget <= 0 {
            lines.append("… (truncated after 300 view nodes)")
        }
        return LCAgentToolExecutionOutcome(content: truncateOutput(lines.joined(separator: "\n"), limit: 16_000))
    }

    @MainActor
    static func executeDebugReadTests() async -> LCAgentToolExecutionOutcome {
        guard let manager = DataManager.shared.model.activeDebugManager else {
            return noDebugSessionError
        }
        do {
            let result = try await manager.fetchTestEvents()
            if !result.available {
                return LCAgentToolExecutionOutcome(
                    content: "Test event stream is not available in this guest session (ok=\(result.ok), available=false)."
                )
            }
            if result.events.isEmpty {
                return LCAgentToolExecutionOutcome(
                    content: "Test events available (ok=\(result.ok)), 0 events recorded so far."
                )
            }
            var lines: [String] = ["Test events (\(result.events.count)):"]
            for (idx, event) in result.events.prefix(100).enumerated() {
                let pairs = event.keys.sorted().map { "\($0)=\(event[$0] ?? "")" }.joined(separator: ", ")
                lines.append("[\(idx)] \(pairs)")
            }
            if result.events.count > 100 {
                lines.append("… (\(result.events.count - 100) more events omitted)")
            }
            return LCAgentToolExecutionOutcome(content: truncateOutput(lines.joined(separator: "\n")))
        } catch {
            return LCAgentToolExecutionOutcome(
                content: "Failed to read test events: \(error.localizedDescription)",
                isError: true
            )
        }
    }
}
