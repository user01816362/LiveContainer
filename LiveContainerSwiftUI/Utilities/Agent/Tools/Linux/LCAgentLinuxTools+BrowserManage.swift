//
//  LCAgentLinuxTools+BrowserManage.swift
//  LiveContainerSwiftUI
//
//  Native WKWebView Linux Workspace Browser tab control, DevTools inspection,
//  JavaScript evaluation, bookmarks, history, and snapshots (`linux_browser`).
//

import Foundation

extension LCAgentLinuxTools {
    // MARK: - 5. linux_browser

    @MainActor
    static func executeLinuxBrowser(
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
}
