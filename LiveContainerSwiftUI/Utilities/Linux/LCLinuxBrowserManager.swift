//
//  LCLinuxBrowserManager.swift
//  LiveContainerSwiftUI
//
//  Native WebKit browser manager singleton for the Linux Hub's Liquid Glass
//  Browser tab, managing bounded multi-tab lifecycles, bookmarks/history
//  persistence, single-execution async JavaScript evaluation, memory-warning
//  log reclamation, and JPEG viewport snapshots for the AI Agent.
//

import Foundation
import Observation
import UIKit
import WebKit

// MARK: - Browser Manager Singleton

@MainActor
@Observable
final class LCLinuxBrowserManager {
    static let shared = LCLinuxBrowserManager()

    static let maxTabs = 16
    private static let bookmarksStorageKey = "LCLinuxBrowser.bookmarks.v1"
    private static let recentURLsStorageKey = "LCLinuxBrowser.recentURLs.v1"
    private static let maxRecentURLs = 30

    var tabs: [LCLinuxBrowserTabModel] = []
    var activeTabId: UUID? = nil {
        didSet {
            if oldValue != activeTabId,
               let oldId = oldValue,
               let previousTab = tabs.first(where: { $0.id == oldId }) {
                previousTab.dismissPendingJSDialog()
            }
        }
    }
    var bookmarks: [LCBrowserBookmark] = []
    var recentURLs: [String] = []
    var noticeMessage: String? = nil

    @ObservationIgnored nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?

    var activeTab: LCLinuxBrowserTabModel? {
        if let activeTabId, let match = tabs.first(where: { $0.id == activeTabId }) {
            return match
        }
        return tabs.first
    }

    var isAtTabLimit: Bool {
        tabs.count >= Self.maxTabs
    }

    private init() {
        loadBookmarks()
        loadRecentURLs()
        installMemoryWarningObserver()
    }

    deinit {
        if let observer = memoryWarningObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func installMemoryWarningObserver() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMemoryWarning()
            }
        }
    }

    func handleMemoryWarning() {
        let currentActiveId = activeTab?.id
        for tab in tabs {
            tab.trimForMemoryWarning(keepActive: tab.id == currentActiveId)
        }
    }

    func ensureInitialTab() {
        if tabs.isEmpty {
            _ = newTab(urlString: nil, select: true)
        } else if activeTabId == nil || !tabs.contains(where: { $0.id == activeTabId }) {
            activeTabId = tabs.first?.id
        }
    }

    func selectTab(id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        activeTabId = id
    }

    @discardableResult
    func newTab(urlString: String? = nil, select: Bool = true) -> LCLinuxBrowserTabModel {
        let trimmedURL = urlString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if tabs.count >= Self.maxTabs, let reused = activeTab ?? tabs.last {
            noticeMessage = "Tab limit reached (\(Self.maxTabs) tabs). Close a tab to open another."
            if select {
                activeTabId = reused.id
            }
            if !trimmedURL.isEmpty, let resolved = Self.resolveURL(from: trimmedURL) {
                reused.load(url: resolved)
            }
            return reused
        }

        let inheritedUA = activeTab?.userAgentMode ?? .mobile
        let tab = LCLinuxBrowserTabModel(userAgentMode: inheritedUA)
        tabs.append(tab)
        if select || activeTabId == nil {
            activeTabId = tab.id
        }
        if !trimmedURL.isEmpty, let resolved = Self.resolveURL(from: trimmedURL) {
            tab.load(url: resolved)
        }
        return tab
    }

    func closeTab(id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let removed = tabs.remove(at: index)
        removed.dismissPendingJSDialog()
        removed.tearDown()

        if tabs.isEmpty {
            activeTabId = nil
            ensureInitialTab()
            return
        }

        if activeTabId == id {
            let nextIndex = min(index, tabs.count - 1)
            activeTabId = tabs[nextIndex].id
        }
    }

    func tab(for id: UUID?) -> LCLinuxBrowserTabModel? {
        ensureInitialTab()
        if let id, let match = tabs.first(where: { $0.id == id }) {
            return match
        }
        return activeTab
    }

    func navigate(_ rawInput: String, inTabId: UUID? = nil) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let url = Self.resolveURL(from: trimmed) else { return }

        ensureInitialTab()
        let target: LCLinuxBrowserTabModel
        if let inTabId, let match = tabs.first(where: { $0.id == inTabId }) {
            target = match
        } else if let current = activeTab {
            target = current
        } else {
            target = newTab(urlString: nil, select: true)
        }

        activeTabId = target.id
        target.load(url: url)
    }

    func reload() {
        activeTab?.reload()
    }

    func stopLoading() {
        activeTab?.stopLoading()
    }

    func goBack() {
        activeTab?.goBack()
    }

    func goForward() {
        activeTab?.goForward()
    }

    func toggleUserAgentMode() {
        guard let tab = activeTab else { return }
        let next: LCBrowserUserAgentMode = (tab.userAgentMode == .mobile) ? .desktop : .mobile
        tab.setUserAgentMode(next)
    }

    /// Evaluates JavaScript ONCE via `callAsyncJavaScript` and formats any return
    /// value (including `undefined`, Promises, DOM nodes, BigInt, circular objects)
    /// into a string inside the page world so WebKit never throws unsupported-type
    /// errors or re-executes side-effecting expressions.
    func evaluateJavaScript(_ script: String, tabId: UUID? = nil) async throws -> String {
        guard let target = tab(for: tabId) else {
            throw LCLinuxBrowserError.noActiveTab
        }

        let functionBody = Self.buildSingleShotAsyncJSBody(for: script)
        do {
            let result = try await target.webView.callAsyncJavaScript(
                functionBody,
                arguments: [:],
                in: nil,
                contentWorld: .page
            )
            return Self.formatJSResult(result)
        } catch {
            throw LCLinuxBrowserError.javaScriptFailed(error.localizedDescription)
        }
    }

    func captureSnapshotJPEG(tabId: UUID? = nil) async throws -> Data {
        guard let target = tab(for: tabId) else {
            throw LCLinuxBrowserError.noActiveTab
        }

        let webView = target.webView
        if webView.bounds.size.width < 1 || webView.bounds.size.height < 1 {
            webView.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            webView.layoutIfNeeded()
        }

        let config = WKSnapshotConfiguration()
        if webView.bounds.width > 960 {
            config.snapshotWidth = 960
        }

        do {
            let image = try await webView.takeSnapshot(configuration: config)
            guard let jpegData = image.jpegData(compressionQuality: 0.78) else {
                throw LCLinuxBrowserError.snapshotFailed("Unable to encode snapshot as JPEG.")
            }
            return jpegData
        } catch let browserError as LCLinuxBrowserError {
            throw browserError
        } catch {
            throw LCLinuxBrowserError.snapshotFailed(error.localizedDescription)
        }
    }

    // MARK: - Bookmarks & Recent URLs

    func addBookmark(title: String? = nil, url: String? = nil) {
        let targetURL = (url ?? activeTab?.urlString ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetURL.isEmpty, let resolved = Self.resolveURL(from: targetURL) else { return }
        let normalizedURL = resolved.absoluteString

        let resolvedTitle: String
        let candidateTitle = (title ?? activeTab?.displayTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !candidateTitle.isEmpty && candidateTitle != "New Tab" {
            resolvedTitle = candidateTitle
        } else {
            resolvedTitle = resolved.host ?? normalizedURL
        }

        if let existingIndex = bookmarks.firstIndex(where: { $0.url.caseInsensitiveCompare(normalizedURL) == .orderedSame }) {
            bookmarks[existingIndex].title = resolvedTitle
        } else {
            bookmarks.append(LCBrowserBookmark(title: resolvedTitle, url: normalizedURL))
        }
        saveBookmarks()
    }

    func removeBookmark(id: UUID) {
        bookmarks.removeAll { $0.id == id }
        saveBookmarks()
    }

    func isBookmarked(urlString: String) -> Bool {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return bookmarks.contains { $0.url.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    func recordRecentURL(_ urlString: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let scheme = URL(string: trimmed)?.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return
        }
        recentURLs.removeAll { $0 == trimmed }
        recentURLs.insert(trimmed, at: 0)
        if recentURLs.count > Self.maxRecentURLs {
            recentURLs.removeLast(recentURLs.count - Self.maxRecentURLs)
        }
        saveRecentURLs()
    }

    func clearRecentURLs() {
        recentURLs.removeAll()
        saveRecentURLs()
    }

    // MARK: - Smart URL vs Google Search Resolution

    static func resolveURL(from rawInput: String) -> URL? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lowered = trimmed.lowercased()

        // Explicit scheme
        if lowered.hasPrefix("http://")
            || lowered.hasPrefix("https://")
            || lowered.hasPrefix("about:")
            || lowered.hasPrefix("data:") {
            if let direct = URL(string: trimmed) {
                return direct
            }
            if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
               let encodedURL = URL(string: encoded) {
                return encodedURL
            }
        }

        // Port-only shorthand like ":3000" or ":5173/dashboard"
        if trimmed.hasPrefix(":"), trimmed.count > 1 {
            let afterColon = trimmed.dropFirst()
            let portDigits = afterColon.prefix(while: { $0.isNumber })
            if !portDigits.isEmpty,
               let port = Int(portDigits),
               (1...65535).contains(port),
               let url = URL(string: "http://127.0.0.1\(trimmed)") {
                return url
            }
        }

        // Localhost / loopback / IPv4 without scheme -> http://
        if !trimmed.contains(where: { $0.isWhitespace }) {
            if lowered == "localhost"
                || lowered.hasPrefix("localhost:")
                || lowered.hasPrefix("localhost/")
                || lowered == "127.0.0.1"
                || lowered.hasPrefix("127.0.0.1:")
                || lowered.hasPrefix("127.0.0.1/")
                || lowered == "0.0.0.0"
                || lowered.hasPrefix("0.0.0.0:")
                || lowered.hasPrefix("0.0.0.0/")
                || lowered == "[::1]"
                || lowered.hasPrefix("[::1]:")
                || lowered.hasPrefix("[::1]/") {
                if let url = URL(string: "http://\(trimmed)") {
                    return url
                }
            }

            if isIPv4HostPrefix(trimmed), let url = URL(string: "http://\(trimmed)") {
                return url
            }

            // Domain with TLD (e.g. github.com, docs.swift.org/path, app.local:8080)
            if looksLikeDomain(trimmed) {
                let candidateScheme = isLocalDomain(trimmed) ? "http" : "https"
                if let url = URL(string: "\(candidateScheme)://\(trimmed)") {
                    return url
                }
            }
        }

        // Fallback: Google search
        var components = URLComponents(string: "https://www.google.com/search")
        components?.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        return components?.url
    }

    private static func isIPv4HostPrefix(_ value: String) -> Bool {
        let hostPart = value
            .split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first
            .map(String.init) ?? value
        let hostWithoutPort = hostPart
            .split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first
            .map(String.init) ?? hostPart
        let octets = hostWithoutPort.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        return octets.allSatisfy { part in
            guard !part.isEmpty, let num = Int(part), (0...255).contains(num) else { return false }
            return part.allSatisfy(\.isNumber)
        }
    }

    private static func isLocalDomain(_ value: String) -> Bool {
        let hostPart = value
            .split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first
            .map(String.init) ?? value
        let host = (hostPart
            .split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first
            .map(String.init) ?? hostPart).lowercased()
        return host.hasSuffix(".local") || host.hasSuffix(".localhost")
    }

    private static func looksLikeDomain(_ value: String) -> Bool {
        let hostPart = value
            .split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first
            .map(String.init) ?? value
        let hostComponents = hostPart.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let host = String(hostComponents.first ?? "")
        if hostComponents.count == 2 {
            guard let port = Int(hostComponents[1]), (1...65535).contains(port) else {
                return false
            }
        }
        guard host.contains("."),
              !host.hasPrefix("."),
              !host.hasSuffix(".") else {
            return false
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        guard let tld = labels.last, tld.count >= 2, tld.allSatisfy(\.isLetter) else {
            return false
        }
        let allowedHostChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-."))
        return host.unicodeScalars.allSatisfy { allowedHostChars.contains($0) }
    }

    // MARK: - Single-Shot Async JS Formatting

    private static func buildSingleShotAsyncJSBody(for rawScript: String) -> String {
        let trimmed = rawScript.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutTrailingSemicolon: String
        if trimmed.hasSuffix(";") {
            withoutTrailingSemicolon = String(trimmed.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            withoutTrailingSemicolon = trimmed
        }

        let invocation: String
        if looksLikeStatementBlock(trimmed, stripped: withoutTrailingSemicolon) {
            invocation = """
            const __lcVal = await (async () => {
            \(trimmed)
            })();
            """
        } else {
            invocation = """
            const __lcVal = await (async () => (
            \(withoutTrailingSemicolon)
            ))();
            """
        }

        return """
        const __lcFormat = (val) => {
          if (val === undefined) return "undefined";
          if (val === null) return "null";
          const t = typeof val;
          if (t === "string") return val;
          if (t === "number" || t === "boolean" || t === "bigint" || t === "symbol" || t === "function") return String(val);
          if (val instanceof Error) return val.stack ? String(val.stack) : (val.name + ": " + val.message);
          if (typeof Element !== "undefined" && val instanceof Element) {
            try {
              const html = String(val.outerHTML || "");
              return html.length > 1000 ? html.slice(0, 1000) + "…" : html;
            } catch (_) {
              return String(val);
            }
          }
          try {
            const seen = typeof WeakSet !== "undefined" ? new WeakSet() : null;
            const json = JSON.stringify(val, (_, value) => {
              if (typeof value === "object" && value !== null && seen) {
                if (seen.has(value)) return "[Circular]";
                seen.add(value);
              }
              if (typeof value === "bigint") return value.toString();
              return value;
            }, 2);
            if (typeof json === "string") return json;
          } catch (_) {}
          try { return String(val); } catch (_) { return "[Unserializable]"; }
        };
        \(invocation)
        return __lcFormat(__lcVal);
        """
    }

    private static func looksLikeStatementBlock(_ raw: String, stripped: String) -> Bool {
        guard !stripped.isEmpty else { return true }
        let statementPrefixes = [
            "return ", "return;", "const ", "let ", "var ",
            "if ", "if(", "for ", "for(", "while ", "while(",
            "switch ", "switch(", "try ", "try{", "throw ",
            "class ", "function ", "async function ", "do ", "do{"
        ]
        if statementPrefixes.contains(where: { stripped.hasPrefix($0) }) {
            return true
        }
        // Multiple statements separated by semicolons outside quotes
        var inSingle = false
        var inDouble = false
        var inBacktick = false
        var escaped = false
        for ch in stripped {
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" && (inSingle || inDouble || inBacktick) {
                escaped = true
                continue
            }
            if ch == "'" && !inDouble && !inBacktick { inSingle.toggle(); continue }
            if ch == "\"" && !inSingle && !inBacktick { inDouble.toggle(); continue }
            if ch == "`" && !inSingle && !inDouble { inBacktick.toggle(); continue }
            if ch == ";" && !inSingle && !inDouble && !inBacktick {
                return true
            }
        }
        return false
    }

    private static func formatJSResult(_ result: Any?) -> String {
        guard let result else { return "undefined" }
        if result is NSNull { return "null" }
        if let str = result as? String { return str }
        if let num = result as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? "true" : "false"
            }
            return num.stringValue
        }
        if JSONSerialization.isValidJSONObject(result),
           let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]),
           let jsonString = String(data: data, encoding: .utf8) {
            return jsonString
        }
        return String(describing: result)
    }

    // MARK: - Persistence

    private static let defaultBookmarks: [LCBrowserBookmark] = [
        LCBrowserBookmark(title: "Localhost :3000", url: "http://127.0.0.1:3000"),
        LCBrowserBookmark(title: "Localhost :5173", url: "http://127.0.0.1:5173"),
        LCBrowserBookmark(title: "Google", url: "https://www.google.com"),
        LCBrowserBookmark(title: "GitHub", url: "https://github.com"),
        LCBrowserBookmark(title: "Apple Developer Docs", url: "https://developer.apple.com/documentation")
    ]

    private func loadBookmarks() {
        if let data = UserDefaults.standard.data(forKey: Self.bookmarksStorageKey),
           let decoded = try? JSONDecoder().decode([LCBrowserBookmark].self, from: data) {
            bookmarks = decoded
        } else {
            bookmarks = Self.defaultBookmarks
            saveBookmarks()
        }
    }

    private func saveBookmarks() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            UserDefaults.standard.set(data, forKey: Self.bookmarksStorageKey)
        }
    }

    private func loadRecentURLs() {
        if let stored = UserDefaults.standard.stringArray(forKey: Self.recentURLsStorageKey) {
            recentURLs = stored
        }
    }

    private func saveRecentURLs() {
        UserDefaults.standard.set(recentURLs, forKey: Self.recentURLsStorageKey)
    }
}
