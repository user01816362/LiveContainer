//
//  LCAgentHTMLBlockView.swift
//  LiveContainerSwiftUI
//
//  Sandboxed offline WKWebView renderer for AI ```html / ```htm / ```xhtml and
//  interactive ```js / ```javascript blocks with strict Content-Security-Policy,
//  zero host script-message bridge, non-persistent data store, Preview | Code
//  toggle, reload, fullscreen sheet, and async PNG snapshot Copy/Share.
//

import Foundation
import SwiftUI
import UIKit
import WebKit

// MARK: - Sandboxed HTML/JS Document Builder

nonisolated enum LCAgentHTMLSandboxBuilder {
    static let maxSourceUTF8Bytes = 256_000

    static let cspPolicy = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; media-src 'none'; connect-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none';"

    private static let headOpenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<head(?:\s[^>]*)?>"#,
        options: [.caseInsensitive]
    )

    private static let htmlOpenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<html(?:\s[^>]*)?>"#,
        options: [.caseInsensitive]
    )

    private static let titleRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<title[^>]*>(.*?)</title>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )

    static func isJavaScriptLanguage(_ language: String) -> Bool {
        let lower = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "js" || lower == "javascript"
    }

    static func shouldDefaultJSPreview(_ code: String) -> Bool {
        let directTokens = [
            "document.",
            "createElement",
            "innerHTML",
            "Chart(",
            "getContext("
        ]
        if directTokens.contains(where: { code.contains($0) }) {
            return true
        }
        let lower = code.lowercased()
        return lower.contains("canvas") || lower.contains("svg")
    }

    static func extractTitle(from source: String, isJavaScript: Bool) -> String? {
        guard !isJavaScript, source.utf8.count <= maxSourceUTF8Bytes else { return nil }
        guard let regex = titleRegex else { return nil }
        let nsSource = source as NSString
        guard let match = regex.firstMatch(in: source, range: NSRange(location: 0, length: min(nsSource.length, 8_192))),
              match.numberOfRanges >= 2 else {
            return nil
        }
        let raw = nsSource.substring(with: match.range(at: 1))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        return String(raw.prefix(64))
    }

    static func buildDocument(source: String, isJavaScript: Bool) -> String {
        if isJavaScript {
            return buildJavaScriptHarness(source)
        }
        return injectSecurityHead(into: source)
    }

    private static var securityHeadTags: String {
        """
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
        <meta http-equiv="Content-Security-Policy" content="\(cspPolicy)">
        <style>:root { color-scheme: light dark; }</style>
        """
    }

    private static func injectSecurityHead(into rawHTML: String) -> String {
        let nsHTML = rawHTML as NSString
        let fullRange = NSRange(location: 0, length: nsHTML.length)

        if let headMatch = headOpenRegex?.firstMatch(in: rawHTML, range: fullRange) {
            let insertAt = headMatch.range.location + headMatch.range.length
            let prefix = nsHTML.substring(to: insertAt)
            let suffix = nsHTML.substring(from: insertAt)
            return "\(prefix)\n\(securityHeadTags)\n\(suffix)"
        }

        if let htmlMatch = htmlOpenRegex?.firstMatch(in: rawHTML, range: fullRange) {
            let insertAt = htmlMatch.range.location + htmlMatch.range.length
            let prefix = nsHTML.substring(to: insertAt)
            let suffix = nsHTML.substring(from: insertAt)
            return "\(prefix)\n<head>\n\(securityHeadTags)\n</head>\n\(suffix)"
        }

        return """
        <!doctype html>
        <html>
        <head>
        \(securityHeadTags)
        <style>
        html, body {
            margin: 0;
            padding: 10px;
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
            -webkit-text-size-adjust: 100%;
            background: transparent;
            box-sizing: border-box;
        }
        *, *::before, *::after { box-sizing: inherit; }
        </style>
        </head>
        <body>
        \(rawHTML)
        </body>
        </html>
        """
    }

    private static func buildJavaScriptHarness(_ rawJS: String) -> String {
        let safeJS = rawJS.replacingOccurrences(
            of: "</script",
            with: "<\\/script",
            options: [.caseInsensitive]
        )

        return """
        <!doctype html>
        <html>
        <head>
        \(securityHeadTags)
        <style>
        html, body {
            margin: 0;
            padding: 12px;
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
            -webkit-text-size-adjust: 100%;
            background: transparent;
            box-sizing: border-box;
        }
        *, *::before, *::after { box-sizing: inherit; }
        #app:empty { display: none; }
        #canvas {
            display: none;
            max-width: 100%;
            height: auto;
            border-radius: 10px;
        }
        #console {
            margin: 8px 0 0 0;
            padding: 10px 12px;
            border-radius: 10px;
            font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
            font-size: 12px;
            line-height: 1.45;
            white-space: pre-wrap;
            word-break: break-word;
            background: rgba(128, 128, 128, 0.12);
        }
        #console:empty { display: none; }
        .lc-warn { color: #d97706; }
        .lc-err { color: #dc2626; }
        .lc-muted { opacity: 0.65; }
        </style>
        </head>
        <body>
        <div id="app"></div>
        <canvas id="canvas" width="320" height="200"></canvas>
        <pre id="console"></pre>
        <script>
        (function() {
            var out = document.getElementById('console');
            var canvasEl = document.getElementById('canvas');
            var appEl = document.getElementById('app');
            if (canvasEl && canvasEl.getContext) {
                var origGetContext = canvasEl.getContext.bind(canvasEl);
                canvasEl.getContext = function() {
                    canvasEl.style.display = 'block';
                    return origGetContext.apply(canvasEl, arguments);
                };
            }
            function formatArg(v) {
                if (typeof v === 'string') return v;
                if (v instanceof Error) return v.stack || v.message || String(v);
                try { return JSON.stringify(v, null, 2); } catch (_) { return String(v); }
            }
            function appendLine(args, cls) {
                if (!out) return;
                var span = document.createElement('span');
                if (cls) span.className = cls;
                var parts = [];
                for (var i = 0; i < args.length; i++) parts.push(formatArg(args[i]));
                span.textContent = parts.join(' ') + '\\n';
                out.appendChild(span);
            }
            console.log = function() { appendLine(arguments, ''); };
            console.info = function() { appendLine(arguments, ''); };
            console.debug = function() { appendLine(arguments, 'lc-muted'); };
            console.warn = function() { appendLine(arguments, 'lc-warn'); };
            console.error = function() { appendLine(arguments, 'lc-err'); };
            window.onerror = function(msg, _src, line) {
                appendLine(['Error (line ' + line + '): ' + msg], 'lc-err');
                return true;
            };
            window.onunhandledrejection = function(ev) {
                appendLine(['Unhandled rejection: ' + (ev && ev.reason ? formatArg(ev.reason) : 'unknown')], 'lc-err');
            };
            try {
        \(safeJS)
            } catch (e) {
                appendLine([e instanceof Error ? (e.stack || e.message) : String(e)], 'lc-err');
            }
            if (out && !out.textContent && appEl && !appEl.childNodes.length && canvasEl && canvasEl.style.display === 'none') {
                appendLine(['Script executed with no visual or console output.'], 'lc-muted');
            }
        })();
        </script>
        </body>
        </html>
        """
    }
}

// MARK: - Sandboxed WKWebView Controller (Zero Host Bridge)

@MainActor
private final class LCAgentHTMLWebController: NSObject, WKNavigationDelegate, WKUIDelegate {
    private(set) var webView: WKWebView?
    private var loadedHTML: String?
    private var lastSnapshot: UIImage?
    private var hasMeasuredCurrentLoad = false

    var onHeightMeasured: ((CGFloat) -> Void)?
    var onLoadingChanged: ((Bool) -> Void)?

    func ensureWebView(allowVerticalScroll: Bool) -> WKWebView {
        if let existing = webView {
            existing.scrollView.isScrollEnabled = allowVerticalScroll
            return existing
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.allowsInlineMediaPlayback = false
        config.allowsAirPlayForMediaPlayback = false
        config.allowsPictureInPictureMediaPlayback = false

        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.bounces = allowVerticalScroll
        view.scrollView.isScrollEnabled = allowVerticalScroll
        self.webView = view
        return view
    }

    func loadIfNeeded(_ html: String, force: Bool = false) {
        guard let webView else { return }
        if !force && loadedHTML == html {
            return
        }
        loadedHTML = html
        hasMeasuredCurrentLoad = false
        Task { @MainActor [weak self] in
            self?.onLoadingChanged?(true)
        }
        webView.loadHTMLString(html, baseURL: nil)
    }

    func reload() {
        guard let html = loadedHTML else { return }
        loadIfNeeded(html, force: true)
    }

    func takeSnapshot() async -> UIImage? {
        guard let webView else { return lastSnapshot }
        let snapshot = try? await webView.takeSnapshot(configuration: nil)
        if let snapshot {
            lastSnapshot = snapshot
            return snapshot
        }
        return lastSnapshot
    }

    // MARK: WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        let isInitialLoad = navigationAction.navigationType == .other
        let urlString = navigationAction.request.url?.absoluteString
        let isBlank = (urlString == nil || urlString == "about:blank")
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        return (isInitialLoad && isBlank && isMainFrame) ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onLoadingChanged?(false)
        guard !hasMeasuredCurrentLoad else { return }
        hasMeasuredCurrentLoad = true

        let measureJS = "Math.max(document.body ? document.body.scrollHeight : 0, document.documentElement ? document.documentElement.scrollHeight : 0)"
        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView else { return }
            if let number = try? await webView.evaluateJavaScript(measureJS) as? NSNumber {
                let rawHeight = CGFloat(number.doubleValue)
                if rawHeight.isFinite && rawHeight > 0 {
                    let clamped = min(420, max(180, rawHeight))
                    self.onHeightMeasured?(clamped)
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        onLoadingChanged?(false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        onLoadingChanged?(false)
    }

    // MARK: WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        completionHandler()
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        completionHandler(false)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (String?) -> Void
    ) {
        completionHandler(nil)
    }
}

private struct LCAgentHTMLWebViewRepresentable: UIViewRepresentable {
    let controller: LCAgentHTMLWebController
    let htmlDocument: String
    let allowVerticalScroll: Bool
    let reloadToken: Int
    let onHeightMeasured: ((CGFloat) -> Void)?
    let onLoadingChanged: ((Bool) -> Void)?

    final class Coordinator {
        var lastReloadToken: Int = 0
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        controller.onHeightMeasured = onHeightMeasured
        controller.onLoadingChanged = onLoadingChanged
        let view = controller.ensureWebView(allowVerticalScroll: allowVerticalScroll)
        context.coordinator.lastReloadToken = reloadToken
        controller.loadIfNeeded(htmlDocument)
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        controller.onHeightMeasured = onHeightMeasured
        controller.onLoadingChanged = onLoadingChanged
        uiView.scrollView.isScrollEnabled = allowVerticalScroll
        if context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastReloadToken = reloadToken
            controller.loadIfNeeded(htmlDocument, force: true)
        } else {
            controller.loadIfNeeded(htmlDocument, force: false)
        }
    }
}

// MARK: - Public HTML / Interactive JS Block View

struct LCAgentHTMLBlockView: View {
    let source: String
    let language: String
    let isClosed: Bool
    let defaultToPreview: Bool

    @State private var controller = LCAgentHTMLWebController()
    @State private var contentHeight: CGFloat = 220
    @State private var isLoading = true
    @State private var reloadToken = 0
    @State private var showFullscreenSheet = false

    static func shouldDefaultJSPreview(_ code: String) -> Bool {
        LCAgentHTMLSandboxBuilder.shouldDefaultJSPreview(code)
    }

    private var isJavaScript: Bool {
        LCAgentHTMLSandboxBuilder.isJavaScriptLanguage(language)
    }

    private var badgeLabel: String {
        isJavaScript ? "JS" : "HTML"
    }

    private var badgeIcon: String {
        isJavaScript ? "curlybraces" : "globe"
    }

    private var badgeTint: Color {
        isJavaScript ? .orange : .teal
    }

    var body: some View {
        if source.utf8.count > LCAgentHTMLSandboxBuilder.maxSourceUTF8Bytes {
            oversizedFallbackCard
        } else if !isClosed {
            if isJavaScript {
                LCAgentCodeBlockView(language: language, code: source, isClosed: false)
            } else {
                LCAgentRichStreamingCard(
                    badge: badgeLabel,
                    systemImage: badgeIcon,
                    statusText: "Streaming HTML preview…",
                    tint: badgeTint
                )
            }
        } else {
            let document = LCAgentHTMLSandboxBuilder.buildDocument(source: source, isJavaScript: isJavaScript)
            let extractedTitle = LCAgentHTMLSandboxBuilder.extractTitle(from: source, isJavaScript: isJavaScript)

            LCAgentRichBlockCard(
                badge: badgeLabel,
                badgeIcon: badgeIcon,
                badgeTint: badgeTint,
                title: extractedTitle,
                rawLanguage: language,
                rawSource: source,
                isClosed: isClosed,
                exportFilename: extractedTitle ?? (isJavaScript ? "js-preview" : "html-preview"),
                initialDisplayMode: defaultToPreview ? .preview : .code,
                asyncImageProvider: {
                    await controller.takeSnapshot()
                },
                extraControls: {
                    LCAgentRichIconButton(
                        systemImage: "arrow.clockwise",
                        accessibilityLabel: "Reload preview"
                    ) {
                        reloadToken += 1
                    }

                    LCAgentRichIconButton(
                        systemImage: "arrow.up.left.and.arrow.down.right",
                        accessibilityLabel: "Open fullscreen interactive preview"
                    ) {
                        showFullscreenSheet = true
                    }
                },
                previewContent: {
                    ZStack {
                        LCAgentHTMLWebViewRepresentable(
                            controller: controller,
                            htmlDocument: document,
                            allowVerticalScroll: contentHeight >= 418,
                            reloadToken: reloadToken,
                            onHeightMeasured: { measured in
                                if abs(contentHeight - measured) > 4 {
                                    contentHeight = measured
                                }
                            },
                            onLoadingChanged: { loading in
                                isLoading = loading
                            }
                        )
                        .frame(height: contentHeight)

                        if isLoading {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .background(Color(uiColor: .secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                    }
                }
            )
            .sheet(isPresented: $showFullscreenSheet) {
                LCAgentHTMLFullscreenSheet(
                    title: extractedTitle ?? (isJavaScript ? "JavaScript Preview" : "HTML Preview"),
                    htmlDocument: document
                )
            }
        }
    }

    private var oversizedFallbackCard: some View {
        let sizeKB = max(1, (source.utf8.count + 1_023) / 1_024)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                LCStatusPill(text: badgeLabel, systemImage: badgeIcon, tint: badgeTint)
                Spacer(minLength: 4)
                Text("\(sizeKB) KB")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text("Preview exceeds the 256 KB rendering limit and was skipped to protect memory.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .lcRichCardSurface()
    }
}

// MARK: - Fullscreen Interactive Preview Sheet

private struct LCAgentHTMLFullscreenSheet: View {
    let title: String
    let htmlDocument: String

    @Environment(\.dismiss) private var dismiss
    @State private var controller = LCAgentHTMLWebController()
    @State private var reloadToken = 0
    @State private var isLoading = true

    var body: some View {
        NavigationStack {
            ZStack {
                LCAgentHTMLWebViewRepresentable(
                    controller: controller,
                    htmlDocument: htmlDocument,
                    allowVerticalScroll: true,
                    reloadToken: reloadToken,
                    onHeightMeasured: nil,
                    onLoadingChanged: { loading in
                        isLoading = loading
                    }
                )
                .ignoresSafeArea(edges: .bottom)

                if isLoading {
                    ProgressView()
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        reloadToken += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Reload preview")
                }
            }
        }
    }
}
