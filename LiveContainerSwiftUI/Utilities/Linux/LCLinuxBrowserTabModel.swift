//
//  LCLinuxBrowserTabModel.swift
//  LiveContainerSwiftUI
//
//  Per-tab WKWebView lifecycle model for the Linux Workspace Browser, including
//  `.atDocumentStart` DevTools console/network instrumentation, localhost TLS
//  tolerance, bounded logs/REPL history, and safe JS dialog resolution.
//

import Foundation
import Observation
import UIKit
import WebKit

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
        owner?.dismissPendingJSDialog()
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
    private static let maxREPLEntries = 100
    private static let maxConsoleMessageLength = 4_096
    private static let maxNetworkURLLength = 2_048
    private static let maxREPLEntryLength = 8_192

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
    var replHistory: [LCBrowserREPLEntry] = []
    var lastError: String? = nil
    var pendingJSAlert: LCBrowserPendingJSDialog? = nil

    @ObservationIgnored nonisolated(unsafe) private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var delegateBridge: LCLinuxBrowserTabDelegate?
    @ObservationIgnored private var isTornDown = false

    init(id: UUID = UUID(), userAgentMode: LCBrowserUserAgentMode = .mobile) {
        self.id = id
        self.userAgentMode = userAgentMode

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false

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

    deinit {
        for obs in observations {
            obs.invalidate()
        }
        observations.removeAll()
        // Any still-held `pendingJSAlert` is released when this model deallocates,
        // and its one-shot completion box dispatches the safe fallback on MainActor.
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
        dismissPendingJSDialog()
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
        dismissPendingJSDialog()
        lastError = nil
        if webView.url != nil {
            webView.reload()
        } else if let url = URL(string: urlString) {
            load(url: url)
        }
    }

    func stopLoading() {
        dismissPendingJSDialog()
        webView.stopLoading()
    }

    func goBack() {
        dismissPendingJSDialog()
        if webView.canGoBack {
            webView.goBack()
        }
    }

    func goForward() {
        dismissPendingJSDialog()
        if webView.canGoForward {
            webView.goForward()
        }
    }

    func setUserAgentMode(_ mode: LCBrowserUserAgentMode) {
        guard userAgentMode != mode else { return }
        dismissPendingJSDialog()
        userAgentMode = mode
        webView.customUserAgent = mode.customUserAgent
        if webView.url != nil {
            webView.reload()
        }
    }

    func appendREPL(expression: String, output: String, isError: Bool) {
        let entry = LCBrowserREPLEntry(
            expression: Self.clamp(expression, maxLength: Self.maxREPLEntryLength),
            output: Self.clamp(output, maxLength: Self.maxREPLEntryLength),
            isError: isError
        )
        replHistory.append(entry)
        if replHistory.count > Self.maxREPLEntries {
            replHistory.removeFirst(replHistory.count - Self.maxREPLEntries)
        }
    }

    func clearDevTools() {
        consoleLogs.removeAll(keepingCapacity: false)
        networkLogs.removeAll(keepingCapacity: false)
        replHistory.removeAll(keepingCapacity: false)
    }

    func clearConsole() {
        consoleLogs.removeAll(keepingCapacity: false)
    }

    func clearNetwork() {
        networkLogs.removeAll(keepingCapacity: false)
    }

    func clearREPL() {
        replHistory.removeAll(keepingCapacity: false)
    }

    func trimForMemoryWarning(keepActive: Bool) {
        if keepActive {
            if consoleLogs.count > 50 {
                consoleLogs.removeFirst(consoleLogs.count - 50)
            }
            if networkLogs.count > 30 {
                networkLogs.removeFirst(networkLogs.count - 30)
            }
            if replHistory.count > 20 {
                replHistory.removeFirst(replHistory.count - 20)
            }
        } else {
            consoleLogs.removeAll(keepingCapacity: false)
            networkLogs.removeAll(keepingCapacity: false)
            replHistory.removeAll(keepingCapacity: false)
        }
    }

    func presentJSDialog(_ dialog: LCBrowserPendingJSDialog) {
        guard !isTornDown else {
            dialog.cancelIfNeeded()
            return
        }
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

        dismissPendingJSDialog()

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

        consoleLogs.removeAll(keepingCapacity: false)
        networkLogs.removeAll(keepingCapacity: false)
        replHistory.removeAll(keepingCapacity: false)
    }

    fileprivate func handleScriptMessage(_ message: WKScriptMessage) {
        guard !isTornDown,
              message.name == Self.devToolsHandlerName,
              let body = message.body as? [String: Any],
              let eventType = body["type"] as? String else {
            return
        }

        switch eventType {
        case "console":
            let levelRaw = (body["level"] as? String ?? "log").lowercased()
            let level = LCBrowserConsoleLevel(rawValue: levelRaw) ?? .log
            let msg = Self.clamp(body["message"] as? String ?? "", maxLength: Self.maxConsoleMessageLength)
            let source = Self.clamp(body["source"] as? String ?? "", maxLength: Self.maxNetworkURLLength)
            appendConsole(LCBrowserConsoleEntry(
                level: level,
                message: msg,
                source: source
            ))

        case "network":
            let method = (body["method"] as? String ?? "GET").uppercased()
            let url = Self.clamp(body["url"] as? String ?? "", maxLength: Self.maxNetworkURLLength)
            let status = (body["status"] as? NSNumber)?.intValue ?? 0
            let durationMs = max(0, (body["durationMs"] as? NSNumber)?.intValue ?? 0)
            let kindRaw = (body["kind"] as? String ?? "fetch").lowercased()
            let kind = LCBrowserNetworkKind(rawValue: kindRaw) ?? .fetch
            let errText = (body["error"] as? String).flatMap { $0.isEmpty ? nil : Self.clamp($0, maxLength: Self.maxConsoleMessageLength) }
            appendNetwork(LCBrowserNetworkEntry(
                method: method,
                url: url,
                status: status,
                durationMs: durationMs,
                kind: kind,
                error: errText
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

    private static func clamp(_ text: String, maxLength: Int) -> String {
        guard maxLength > 0, text.count > maxLength else { return text }
        return String(text.prefix(maxLength - 1)) + "…"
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
