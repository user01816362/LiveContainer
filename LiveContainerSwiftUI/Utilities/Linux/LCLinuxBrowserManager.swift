//
//  LCLinuxBrowserManager.swift
//  LiveContainerSwiftUI
//
//  Native WebKit browser manager for the Linux Hub's Liquid Glass Browser tab,
//  providing multi-tab WKWebView lifecycle management, `.atDocumentStart`
//  DevTools console/network instrumentation, localhost self-signed TLS tolerance,
//  JS alert/confirm/prompt bridging, bookmarks/history persistence, JS evaluation,
//  and JPEG viewport snapshots for the AI Agent.
//

import Foundation
import Observation
import UIKit
import WebKit

// MARK: - Browser Models

enum LCBrowserConsoleLevel: String, CaseIterable, Codable, Hashable, Sendable {
    case log
    case info
    case warn
    case error
    case debug
}

struct LCBrowserConsoleEntry: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let level: LCBrowserConsoleLevel
    let message: String
    let source: String
    let timestamp: Date

    init(
        id: UUID = UUID(),
        level: LCBrowserConsoleLevel,
        message: String,
        source: String = "",
        timestamp: Date = Date()
    ) {
        self.id = id
        self.level = level
        self.message = message
        self.source = source
        self.timestamp = timestamp
    }
}

enum LCBrowserNetworkKind: String, CaseIterable, Codable, Hashable, Sendable {
    case fetch
    case xhr
}

struct LCBrowserNetworkEntry: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let method: String
    let url: String
    let status: Int
    let durationMs: Int
    let kind: LCBrowserNetworkKind
    let error: String?
    let timestamp: Date

    init(
        id: UUID = UUID(),
        method: String,
        url: String,
        status: Int,
        durationMs: Int,
        kind: LCBrowserNetworkKind,
        error: String? = nil,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.method = method
        self.url = url
        self.status = status
        self.durationMs = durationMs
        self.kind = kind
        self.error = error
        self.timestamp = timestamp
    }
}

struct LCBrowserBookmark: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var title: String
    var url: String

    init(id: UUID = UUID(), title: String, url: String) {
        self.id = id
        self.title = title
        self.url = url
    }
}

enum LCBrowserUserAgentMode: String, CaseIterable, Codable, Sendable {
    case mobile
    case desktop

    var displayName: String {
        switch self {
        case .mobile:
            return "Mobile"
        case .desktop:
            return "Desktop"
        }
    }

    var systemImage: String {
        switch self {
        case .mobile:
            return "iphone"
        case .desktop:
            return "desktopcomputer"
        }
    }

    var customUserAgent: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let safariStr = "\(v.majorVersion).\(v.minorVersion)"
        switch self {
        case .mobile:
            let osStr = "\(v.majorVersion)_\(v.minorVersion)\(v.patchVersion > 0 ? "_\(v.patchVersion)" : "")"
            return "Mozilla/5.0 (iPhone; CPU iPhone OS \(osStr) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(safariStr) Mobile/15E148 Safari/604.1"
        case .desktop:
            return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(safariStr) Safari/605.1.15"
        }
    }
}

// MARK: - Pending JS Dialog State

@MainActor
final class LCBrowserPendingJSDialog: Identifiable {
    enum Kind {
        case alert
        case confirm
        case prompt(defaultText: String?)
    }

    let id = UUID()
    let kind: Kind
    let message: String
    let origin: String

    private var isResolved = false
    private let alertCompletion: (() -> Void)?
    private let confirmCompletion: ((Bool) -> Void)?
    private let promptCompletion: ((String?) -> Void)?

    init(
        message: String,
        origin: String,
        onAlertDismiss: @escaping () -> Void
    ) {
        self.kind = .alert
        self.message = message
        self.origin = origin
        self.alertCompletion = onAlertDismiss
        self.confirmCompletion = nil
        self.promptCompletion = nil
    }

    init(
        message: String,
        origin: String,
        onConfirm: @escaping (Bool) -> Void
    ) {
        self.kind = .confirm
        self.message = message
        self.origin = origin
        self.alertCompletion = nil
        self.confirmCompletion = onConfirm
        self.promptCompletion = nil
    }

    init(
        message: String,
        defaultText: String?,
        origin: String,
        onPrompt: @escaping (String?) -> Void
    ) {
        self.kind = .prompt(defaultText: defaultText)
        self.message = message
        self.origin = origin
        self.alertCompletion = nil
        self.confirmCompletion = nil
        self.promptCompletion = onPrompt
    }

    func resolveAlert() {
        guard !isResolved else { return }
        isResolved = true
        alertCompletion?()
    }

    func resolveConfirm(_ accepted: Bool) {
        guard !isResolved else { return }
        isResolved = true
        confirmCompletion?(accepted)
    }

    func resolvePrompt(_ text: String?) {
        guard !isResolved else { return }
        isResolved = true
        promptCompletion?(text)
    }

    func cancelIfNeeded() {
        guard !isResolved else { return }
        isResolved = true
        switch kind {
        case .alert:
            alertCompletion?()
        case .confirm:
            confirmCompletion?(false)
        case .prompt:
            promptCompletion?(nil)
        }
    }
}

// MARK: - Browser Error

enum LCLinuxBrowserError: LocalizedError, Sendable {
    case noActiveTab
    case invalidURL(String)
    case javaScriptFailed(String)
    case snapshotFailed(String)

    var errorDescription: String? {
        switch self {
        case .noActiveTab:
            return "No browser tab is available."
        case .invalidURL(let raw):
            return "Could not resolve '\(raw)' into a valid URL."
        case .javaScriptFailed(let reason):
            return "JavaScript evaluation failed: \(reason)"
        case .snapshotFailed(let reason):
            return "Browser snapshot failed: \(reason)"
        }
    }
}

// MARK: - Weak Script Message Handler Proxy

@MainActor
private final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: LCLinuxBrowserTabModel?

    init(target: LCLinuxBrowserTabModel) {
        self.target = target
        super.init()
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        target?.handleScriptMessage(message)
    }
}

// MARK: - Navigation & UI Delegate Bridge

@MainActor
private final class LCLinuxBrowserTabDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    weak var owner: LCLinuxBrowserTabModel?

    init(owner: LCLinuxBrowserTabModel) {
        self.owner = owner
        super.init()
    }

    // MARK: WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        didStartProvisionalNavigation navigation: WKNavigation!
    ) {
        owner?.lastError = nil
    }

    func webView(
        _ webView: WKWebView,
        didFinish navigation: WKNavigation!
    ) {
        guard let owner else { return }
        owner.lastError = nil
        if let title = webView.title, !title.isEmpty {
            owner.title = title
        }
        if let currentURL = webView.url?.absoluteString, !currentURL.isEmpty {
            owner.urlString = currentURL
            LCLinuxBrowserManager.shared.recordRecentURL(currentURL)
        }
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        handleNavigationError(error)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        handleNavigationError(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        owner?.lastError = "Web content process terminated. Tap Reload to recover."
    }

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           LCLinuxBrowserTabModel.isLoopbackHost(space.host),
           let trust = space.serverTrust {
            return (.useCredential, URLCredential(trust: trust))
        }
        return (.performDefaultHandling, nil)
    }

    private func handleNavigationError(_ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        // WebKitFrameLoadInterruptedByPolicyChange (102) occurs normally on downloads/redirects.
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
            return
        }
        owner?.lastError = error.localizedDescription
    }

    // MARK: WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil,
           let targetURL = navigationAction.request.url {
            LCLinuxBrowserManager.shared.newTab(urlString: targetURL.absoluteString, select: true)
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        guard let owner else {
            completionHandler()
            return
        }
        let origin = Self.displayOrigin(for: frame)
        owner.presentJSDialog(
            LCBrowserPendingJSDialog(
                message: message,
                origin: origin,
                onAlertDismiss: completionHandler
            )
        )
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        guard let owner else {
            completionHandler(false)
            return
        }
        let origin = Self.displayOrigin(for: frame)
        owner.presentJSDialog(
            LCBrowserPendingJSDialog(
                message: message,
                origin: origin,
                onConfirm: completionHandler
            )
        )
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (String?) -> Void
    ) {
        guard let owner else {
            completionHandler(nil)
            return
        }
        let origin = Self.displayOrigin(for: frame)
        owner.presentJSDialog(
            LCBrowserPendingJSDialog(
                message: prompt,
                defaultText: defaultText,
                origin: origin,
                onPrompt: completionHandler
            )
        )
    }

    private static func displayOrigin(for frame: WKFrameInfo) -> String {
        let origin = frame.securityOrigin
        if origin.host.isEmpty {
            return "Page"
        }
        if origin.port != 0 {
            return "\(origin.host):\(origin.port)"
        }
        return origin.host
    }
}

// MARK: - Browser Tab Model

@MainActor
@Observable
final class LCLinuxBrowserTabModel: Identifiable {
    static let devToolsHandlerName = "lcDevTools"
    private static let maxConsoleEntries = 300
    private static let maxNetworkEntries = 200

    let id: UUID
    @ObservationIgnored let webView: WKWebView

    var title: String = "New Tab"
    var urlString: String = ""
    var isLoading: Bool = false
    var estimatedProgress: Double = 0
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var userAgentMode: LCBrowserUserAgentMode = .mobile
    var consoleLogs: [LCBrowserConsoleEntry] = []
    var networkLogs: [LCBrowserNetworkEntry] = []
    var lastError: String? = nil
    var pendingJSAlert: LCBrowserPendingJSDialog? = nil

    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var delegateBridge: LCLinuxBrowserTabDelegate?
    @ObservationIgnored private var isTornDown = false

    init(id: UUID = UUID(), userAgentMode: LCBrowserUserAgentMode = .mobile) {
        self.id = id
        self.userAgentMode = userAgentMode

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true

        let devToolsScript = WKUserScript(
            source: Self.devToolsBootstrapScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(devToolsScript)

        self.webView = WKWebView(frame: .zero, configuration: config)
        self.webView.isInspectable = true
        self.webView.allowsBackForwardNavigationGestures = true
        self.webView.customUserAgent = userAgentMode.customUserAgent
        self.webView.backgroundColor = .systemBackground

        let proxy = WeakScriptMessageProxy(target: self)
        config.userContentController.add(proxy, name: Self.devToolsHandlerName)

        let bridge = LCLinuxBrowserTabDelegate(owner: self)
        self.delegateBridge = bridge
        self.webView.navigationDelegate = bridge
        self.webView.uiDelegate = bridge

        installObservations()
    }

    var errorConsoleCount: Int {
        consoleLogs.reduce(into: 0) { count, entry in
            if entry.level == .error { count += 1 }
        }
    }

    var isLocalhost: Bool {
        guard let url = URL(string: urlString), let host = url.host else { return false }
        return Self.isLoopbackHost(host)
    }

    var isSecure: Bool {
        URL(string: urlString)?.scheme?.lowercased() == "https"
    }

    var displayTitle: String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty && trimmedTitle != "New Tab" {
            return trimmedTitle
        }
        if let url = URL(string: urlString), let host = url.host, !host.isEmpty {
            if let port = url.port {
                return "\(host):\(port)"
            }
            return host
        }
        return "New Tab"
    }

    static func isLoopbackHost(_ host: String) -> Bool {
        let normalized = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized == "localhost"
            || normalized == "127.0.0.1"
            || normalized == "::1"
            || normalized == "[::1]"
            || normalized.hasSuffix(".localhost")
    }

    func load(url: URL) {
        lastError = nil
        urlString = url.absoluteString
        if title == "New Tab", let host = url.host, !host.isEmpty {
            title = url.port.map { "\(host):\($0)" } ?? host
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .useProtocolCachePolicy
        webView.load(request)
    }

    func reload() {
        lastError = nil
        if webView.url != nil {
            webView.reload()
        } else if let url = URL(string: urlString) {
            load(url: url)
        }
    }

    func stopLoading() {
        webView.stopLoading()
    }

    func goBack() {
        if webView.canGoBack {
            webView.goBack()
        }
    }

    func goForward() {
        if webView.canGoForward {
            webView.goForward()
        }
    }

    func setUserAgentMode(_ mode: LCBrowserUserAgentMode) {
        guard userAgentMode != mode else { return }
        userAgentMode = mode
        webView.customUserAgent = mode.customUserAgent
        if webView.url != nil {
            webView.reload()
        }
    }

    func clearDevTools() {
        consoleLogs.removeAll(keepingCapacity: false)
        networkLogs.removeAll(keepingCapacity: false)
    }

    func clearConsole() {
        consoleLogs.removeAll(keepingCapacity: false)
    }

    func clearNetwork() {
        networkLogs.removeAll(keepingCapacity: false)
    }

    func presentJSDialog(_ dialog: LCBrowserPendingJSDialog) {
        pendingJSAlert?.cancelIfNeeded()
        pendingJSAlert = dialog
    }

    func dismissPendingJSDialog() {
        pendingJSAlert?.cancelIfNeeded()
        pendingJSAlert = nil
    }

    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true

        pendingJSAlert?.cancelIfNeeded()
        pendingJSAlert = nil

        for obs in observations {
            obs.invalidate()
        }
        observations.removeAll()

        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        delegateBridge = nil

        let controller = webView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: Self.devToolsHandlerName)
        controller.removeAllUserScripts()
    }

    fileprivate func handleScriptMessage(_ message: WKScriptMessage) {
        guard message.name == Self.devToolsHandlerName,
              let body = message.body as? [String: Any],
              let eventType = body["type"] as? String else {
            return
        }

        switch eventType {
        case "console":
            let levelRaw = (body["level"] as? String ?? "log").lowercased()
            let level = LCBrowserConsoleLevel(rawValue: levelRaw) ?? .log
            let msg = body["message"] as? String ?? ""
            let source = body["source"] as? String ?? ""
            appendConsole(LCBrowserConsoleEntry(
                level: level,
                message: msg,
                source: source
            ))

        case "network":
            let method = (body["method"] as? String ?? "GET").uppercased()
            let url = body["url"] as? String ?? ""
            let status = (body["status"] as? NSNumber)?.intValue ?? 0
            let durationMs = max(0, (body["durationMs"] as? NSNumber)?.intValue ?? 0)
            let kindRaw = (body["kind"] as? String ?? "fetch").lowercased()
            let kind = LCBrowserNetworkKind(rawValue: kindRaw) ?? .fetch
            let errText = body["error"] as? String
            appendNetwork(LCBrowserNetworkEntry(
                method: method,
                url: url,
                status: status,
                durationMs: durationMs,
                kind: kind,
                error: (errText?.isEmpty == false) ? errText : nil
            ))

        default:
            break
        }
    }

    private func appendConsole(_ entry: LCBrowserConsoleEntry) {
        consoleLogs.append(entry)
        if consoleLogs.count > Self.maxConsoleEntries {
            consoleLogs.removeFirst(consoleLogs.count - Self.maxConsoleEntries)
        }
    }

    private func appendNetwork(_ entry: LCBrowserNetworkEntry) {
        networkLogs.append(entry)
        if networkLogs.count > Self.maxNetworkEntries {
            networkLogs.removeFirst(networkLogs.count - Self.maxNetworkEntries)
        }
    }

    private func installObservations() {
        observations = [
            webView.observe(\.title, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    if let currentTitle = self.webView.title, !currentTitle.isEmpty {
                        self.title = currentTitle
                    }
                }
            },
            webView.observe(\.url, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    if let currentURL = self.webView.url?.absoluteString, !currentURL.isEmpty {
                        self.urlString = currentURL
                    }
                }
            },
            webView.observe(\.isLoading, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.isLoading = self.webView.isLoading
                }
            },
            webView.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.estimatedProgress = self.webView.estimatedProgress
                }
            },
            webView.observe(\.canGoBack, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.canGoBack = self.webView.canGoBack
                }
            },
            webView.observe(\.canGoForward, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.canGoForward = self.webView.canGoForward
                }
            }
        ]
    }

    // MARK: - .atDocumentStart DevTools Bootstrap

    private static let devToolsBootstrapScript = #"""
    (function() {
      try {
        if (window.__lcDevToolsInstalled) { return; }
        window.__lcDevToolsInstalled = true;

        function post(payload) {
          try {
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.lcDevTools) {
              window.webkit.messageHandlers.lcDevTools.postMessage(payload);
            }
          } catch (_) {}
        }

        function formatArg(val) {
          try {
            if (val === null) return "null";
            if (val === undefined) return "undefined";
            var t = typeof val;
            if (t === "string") return val.length > 2000 ? val.slice(0, 2000) + "…" : val;
            if (t === "number" || t === "boolean" || t === "bigint" || t === "symbol") return String(val);
            if (val instanceof Error) {
              return val.stack ? String(val.stack) : (val.name + ": " + val.message);
            }
            var seen = typeof WeakSet !== "undefined" ? new WeakSet() : null;
            var json = JSON.stringify(val, function(key, value) {
              if (typeof value === "object" && value !== null) {
                if (seen) {
                  if (seen.has(value)) return "[Circular]";
                  seen.add(value);
                }
              }
              if (typeof value === "bigint") return value.toString();
              return value;
            });
            if (typeof json === "string") {
              return json.length > 2000 ? json.slice(0, 2000) + "…" : json;
            }
            return String(val);
          } catch (_) {
            try { return String(val); } catch (__) { return "[Unserializable]"; }
          }
        }

        function currentSource() {
          try { return String(window.location && window.location.href ? window.location.href : ""); } catch (_) { return ""; }
        }

        // 1. Console hooks
        var levels = ["log", "info", "warn", "error", "debug"];
        if (window.console) {
          for (var i = 0; i < levels.length; i++) {
            (function(lvl) {
              try {
                var orig = window.console[lvl];
                if (typeof orig !== "function") return;
                window.console[lvl] = function() {
                  try {
                    var parts = [];
                    for (var j = 0; j < arguments.length; j++) {
                      parts.push(formatArg(arguments[j]));
                    }
                    post({
                      type: "console",
                      level: lvl,
                      message: parts.join(" "),
                      source: currentSource()
                    });
                  } catch (_) {}
                  return orig.apply(this, arguments);
                };
              } catch (_) {}
            })(levels[i]);
          }
        }

        // 2. Global error & unhandled rejection hooks
        try {
          window.addEventListener("error", function(ev) {
            try {
              var msg = (ev && ev.message) ? String(ev.message) : "Script error";
              var src = (ev && ev.filename) ? (ev.filename + ":" + (ev.lineno || 0) + ":" + (ev.colno || 0)) : currentSource();
              post({ type: "console", level: "error", message: msg, source: src });
            } catch (_) {}
          }, true);
        } catch (_) {}

        try {
          window.addEventListener("unhandledrejection", function(ev) {
            try {
              var reason = ev ? ev.reason : "Unknown rejection";
              post({
                type: "console",
                level: "error",
                message: "Unhandled Promise Rejection: " + formatArg(reason),
                source: currentSource()
              });
            } catch (_) {}
          });
        } catch (_) {}

        // 3. window.fetch hook
        try {
          if (typeof window.fetch === "function") {
            var origFetch = window.fetch;
            window.fetch = function(input, init) {
              var method = "GET";
              var url = "";
              var start = Date.now();
              try {
                if (typeof input === "string") {
                  url = input;
                } else if (input && typeof input.url === "string") {
                  url = input.url;
                  if (input.method) method = String(input.method).toUpperCase();
                } else if (input) {
                  url = String(input);
                }
                if (init && init.method) {
                  method = String(init.method).toUpperCase();
                }
              } catch (_) {}

              var promise;
              try {
                promise = origFetch.apply(this, arguments);
              } catch (syncErr) {
                post({
                  type: "network",
                  kind: "fetch",
                  method: method,
                  url: url,
                  status: 0,
                  durationMs: Date.now() - start,
                  error: formatArg(syncErr)
                });
                throw syncErr;
              }

              if (promise && typeof promise.then === "function") {
                return promise.then(function(response) {
                  try {
                    post({
                      type: "network",
                      kind: "fetch",
                      method: method,
                      url: (response && response.url) ? String(response.url) : url,
                      status: (response && typeof response.status === "number") ? response.status : 0,
                      durationMs: Date.now() - start,
                      error: null
                    });
                  } catch (_) {}
                  return response;
                }, function(err) {
                  try {
                    post({
                      type: "network",
                      kind: "fetch",
                      method: method,
                      url: url,
                      status: 0,
                      durationMs: Date.now() - start,
                      error: formatArg(err)
                    });
                  } catch (_) {}
                  throw err;
                });
              }
              return promise;
            };
          }
        } catch (_) {}

        // 4. XMLHttpRequest hook
        try {
          if (typeof window.XMLHttpRequest === "function" && window.XMLHttpRequest.prototype) {
            var xhrProto = window.XMLHttpRequest.prototype;
            var origOpen = xhrProto.open;
            var origSend = xhrProto.send;

            if (typeof origOpen === "function" && typeof origSend === "function") {
              xhrProto.open = function(method, url) {
                try {
                  this.__lcMethod = method ? String(method).toUpperCase() : "GET";
                  this.__lcUrl = url ? String(url) : "";
                } catch (_) {}
                return origOpen.apply(this, arguments);
              };

              xhrProto.send = function() {
                try {
                  var xhr = this;
                  var start = Date.now();
                  var method = xhr.__lcMethod || "GET";
                  var url = xhr.__lcUrl || "";
                  var reported = false;
                  var report = function(errText) {
                    if (reported) return;
                    reported = true;
                    try {
                      var finalUrl = (xhr.responseURL && xhr.responseURL.length > 0) ? String(xhr.responseURL) : url;
                      var status = typeof xhr.status === "number" ? xhr.status : 0;
                      post({
                        type: "network",
                        kind: "xhr",
                        method: method,
                        url: finalUrl,
                        status: status,
                        durationMs: Date.now() - start,
                        error: errText || (status === 0 ? "Network error or aborted" : null)
                      });
                    } catch (_) {}
                  };
                  xhr.addEventListener("loadend", function() { report(null); });
                  xhr.addEventListener("error", function() { report("XHR network error"); });
                  xhr.addEventListener("timeout", function() { report("XHR timeout"); });
                  xhr.addEventListener("abort", function() { report("XHR aborted"); });
                } catch (_) {}
                return origSend.apply(this, arguments);
              };
            }
          }
        } catch (_) {}
      } catch (_) {}
    })();
    """#
}

// MARK: - Browser Manager Singleton

@MainActor
@Observable
final class LCLinuxBrowserManager {
    static let shared = LCLinuxBrowserManager()

    private static let bookmarksStorageKey = "LCLinuxBrowser.bookmarks.v1"
    private static let recentURLsStorageKey = "LCLinuxBrowser.recentURLs.v1"
    private static let maxRecentURLs = 30

    var tabs: [LCLinuxBrowserTabModel] = []
    var activeTabId: UUID? = nil
    var bookmarks: [LCBrowserBookmark] = []
    var recentURLs: [String] = []

    var activeTab: LCLinuxBrowserTabModel? {
        if let activeTabId, let match = tabs.first(where: { $0.id == activeTabId }) {
            return match
        }
        return tabs.first
    }

    private init() {
        loadBookmarks()
        loadRecentURLs()
    }

    func ensureInitialTab() {
        if tabs.isEmpty {
            _ = newTab(urlString: nil, select: true)
        } else if activeTabId == nil || !tabs.contains(where: { $0.id == activeTabId }) {
            activeTabId = tabs.first?.id
        }
    }

    @discardableResult
    func newTab(urlString: String? = nil, select: Bool = true) -> LCLinuxBrowserTabModel {
        let inheritedUA = activeTab?.userAgentMode ?? .mobile
        let tab = LCLinuxBrowserTabModel(userAgentMode: inheritedUA)
        tabs.append(tab)
        if select || activeTabId == nil {
            activeTabId = tab.id
        }
        if let urlString, !urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let resolved = Self.resolveURL(from: urlString) {
                tab.load(url: resolved)
            }
        }
        return tab
    }

    func closeTab(id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let removed = tabs.remove(at: index)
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

    func evaluateJavaScript(_ script: String, tabId: UUID? = nil) async throws -> String {
        guard let target = tab(for: tabId) else {
            throw LCLinuxBrowserError.noActiveTab
        }

        do {
            let result = try await target.webView.evaluateJavaScript(script)
            return Self.formatJSResult(result)
        } catch let wkError as WKError where wkError.code == .javaScriptResultTypeIsUnsupported {
            // Fallback for expressions returning undefined, functions, or DOM nodes.
            let wrapped = """
            (function() {
              var __lcRes = (function() { return (\(script)); })();
              if (__lcRes === undefined) return "undefined";
              if (__lcRes === null) return "null";
              if (typeof __lcRes === "string") return __lcRes;
              if (typeof __lcRes === "number" || typeof __lcRes === "boolean") return String(__lcRes);
              try { return JSON.stringify(__lcRes, null, 2); } catch (_) { return String(__lcRes); }
            })()
            """
            do {
                let fallback = try await target.webView.evaluateJavaScript(wrapped)
                return Self.formatJSResult(fallback)
            } catch {
                return "undefined"
            }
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
