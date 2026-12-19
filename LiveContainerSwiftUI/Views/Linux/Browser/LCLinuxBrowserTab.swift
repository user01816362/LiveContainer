//
//  LCLinuxBrowserTab.swift
//  LiveContainerSwiftUI
//
//  Native iOS 27 Liquid Glass Browser tab for the Linux Workspace Hub with
//  persistent multi-tab WKWebView hosting, 1-tap localhost loopback pills for
//  forwarded Linux ports, collapsible DevTools drawer (Console, Network, JS REPL),
//  bookmarks sheet, JS dialog bridging, and Ask Agent float integration.
//

import SwiftUI
import UIKit
import WebKit
import SwiptermKit

// MARK: - Persistent WKWebView Host

private final class LCLinuxWebViewContainer: UIView {
    weak var hostedWebView: WKWebView?

    func attach(_ webView: WKWebView) {
        if hostedWebView === webView && webView.superview === self {
            return
        }
        hostedWebView?.removeFromSuperview()
        if webView.superview !== self {
            webView.removeFromSuperview()
            webView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(webView)
            NSLayoutConstraint.activate([
                webView.leadingAnchor.constraint(equalTo: leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: trailingAnchor),
                webView.topAnchor.constraint(equalTo: topAnchor),
                webView.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
        }
        hostedWebView = webView
    }
}

private struct LCLinuxWebViewHost: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> LCLinuxWebViewContainer {
        let container = LCLinuxWebViewContainer()
        container.backgroundColor = .systemBackground
        container.attach(webView)
        return container
    }

    func updateUIView(_ uiView: LCLinuxWebViewContainer, context: Context) {
        uiView.attach(webView)
    }
}

// MARK: - DevTools Drawer Models

private enum LCBrowserDevToolsTab: String, CaseIterable, Identifiable {
    case console = "Console"
    case network = "Network"
    case repl = "REPL"

    var id: String { rawValue }
}

private struct LCBrowserREPLEntry: Identifiable {
    let id = UUID()
    let expression: String
    let output: String
    let isError: Bool
    let timestamp = Date()
}

// MARK: - Main Browser Tab View

struct LCLinuxBrowserTab: View {
    @EnvironmentObject private var sharedModel: SharedModel
    let onDismissHub: () -> Void

    private let browserManager = LCLinuxBrowserManager.shared
    private let linuxManager = LCLinuxWorkspaceManager.shared

    @State private var addressText: String = ""
    @FocusState private var isAddressFieldFocused: Bool

    @State private var showDevTools = false
    @State private var selectedDevToolsTab: LCBrowserDevToolsTab = .console
    @State private var replInput: String = ""
    @State private var replHistory: [LCBrowserREPLEntry] = []
    @State private var isEvaluatingREPL = false
    @State private var copiedFeedback = false

    @State private var showBookmarksSheet = false
    @State private var showShareSheet = false
    @State private var jsPromptInput = ""

    private var activeTab: LCLinuxBrowserTabModel? {
        browserManager.activeTab
    }

    private var forwardedTCPPorts: [LinuxPort] {
        linuxManager.forwardedPorts.filter { $0.transportProtocol == .tcp }
    }

    private var shouldShowSecondaryStrip: Bool {
        browserManager.tabs.count > 1 || !forwardedTCPPorts.isEmpty
    }

    private var currentShareURL: URL? {
        guard let raw = activeTab?.urlString, !raw.isEmpty else { return nil }
        return URL(string: raw)
    }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                topChromeBar

                if shouldShowSecondaryStrip {
                    loopbackAndTabsStrip
                }

                if let errorText = activeTab?.lastError, !errorText.isEmpty {
                    errorBanner(errorText)
                }

                ZStack {
                    if let tab = activeTab {
                        LCLinuxWebViewHost(webView: tab.webView)
                            .opacity(tab.urlString.isEmpty && !tab.isLoading ? 0 : 1)

                        if tab.urlString.isEmpty && !tab.isLoading {
                            startPageOverlay
                        }
                    } else {
                        startPageOverlay
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if showDevTools, let tab = activeTab {
                    devToolsDrawer(for: tab)
                        .frame(height: max(220, min(geometry.size.height * 0.38, 400)))
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .background(Color(.systemBackground))
        }
        .onAppear {
            browserManager.ensureInitialTab()
            syncAddressFieldFromActiveTab()
        }
        .onChange(of: browserManager.activeTabId) { _, _ in
            syncAddressFieldFromActiveTab()
        }
        .onChange(of: activeTab?.urlString ?? "") { _, newValue in
            if !isAddressFieldFocused {
                addressText = newValue
            }
        }
        .onChange(of: activeTab?.pendingJSAlert?.id) { _, _ in
            if case .prompt(let defaultText) = activeTab?.pendingJSAlert?.kind {
                jsPromptInput = defaultText ?? ""
            } else {
                jsPromptInput = ""
            }
        }
        .sheet(isPresented: $showBookmarksSheet) {
            LCLinuxBrowserBookmarksSheet(
                browserManager: browserManager,
                onSelectURL: { url in
                    navigateTo(url)
                    showBookmarksSheet = false
                }
            )
        }
        .sheet(isPresented: $showShareSheet) {
            if let shareURL = currentShareURL {
                ActivityViewController(activityItems: [shareURL])
            }
        }
        .alert(
            jsDialogTitle,
            isPresented: jsDialogPresentedBinding
        ) {
            if let dialog = activeTab?.pendingJSAlert {
                switch dialog.kind {
                case .alert:
                    Button("OK") {
                        dialog.resolveAlert()
                        activeTab?.pendingJSAlert = nil
                    }
                case .confirm:
                    Button("Cancel", role: .cancel) {
                        dialog.resolveConfirm(false)
                        activeTab?.pendingJSAlert = nil
                    }
                    Button("OK") {
                        dialog.resolveConfirm(true)
                        activeTab?.pendingJSAlert = nil
                    }
                case .prompt:
                    TextField("Enter value", text: $jsPromptInput)
                    Button("Cancel", role: .cancel) {
                        dialog.resolvePrompt(nil)
                        activeTab?.pendingJSAlert = nil
                    }
                    Button("OK") {
                        dialog.resolvePrompt(jsPromptInput)
                        activeTab?.pendingJSAlert = nil
                    }
                }
            }
        } message: {
            Text(activeTab?.pendingJSAlert?.message ?? "")
        }
    }

    // MARK: - Top Liquid Glass Chrome Bar

    private var topChromeBar: some View {
        VStack(spacing: 6) {
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 6) {
                    Button(action: onDismissHub) {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 34, height: 34)
                            .glassEffect(.regular.interactive(), in: .circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close Linux Workspace")

                    addressBarCapsule

                    Button {
                        sharedModel.openAgent(prompt: nil, floating: true)
                    } label: {
                        Image(systemName: "sparkles")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 34, height: 34)
                            .glassEffect(.regular.interactive(), in: .circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Ask Agent")
                    .accessibilityHint("Opens the floating AI Agent overlay.")

                    overflowMenuButton
                }
            }

            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 6) {
                    Button {
                        browserManager.goBack()
                    } label: {
                        Image(systemName: "chevron.backward")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 32, height: 30)
                            .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .disabled(!(activeTab?.canGoBack ?? false))
                    .opacity((activeTab?.canGoBack ?? false) ? 1 : 0.4)
                    .accessibilityLabel("Back")

                    Button {
                        browserManager.goForward()
                    } label: {
                        Image(systemName: "chevron.forward")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 32, height: 30)
                            .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .disabled(!(activeTab?.canGoForward ?? false))
                    .opacity((activeTab?.canGoForward ?? false) ? 1 : 0.4)
                    .accessibilityLabel("Forward")

                    Button {
                        browserManager.toggleUserAgentMode()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: activeTab?.userAgentMode.systemImage ?? "iphone")
                                .font(.system(size: 12, weight: .semibold))
                            Text(activeTab?.userAgentMode.displayName ?? "Mobile")
                                .font(.caption2.weight(.semibold))
                        }
                        .padding(.horizontal, 9)
                        .frame(height: 30)
                        .glassEffect(
                            activeTab?.userAgentMode == .desktop
                                ? .regular.tint(.accentColor.opacity(0.22)).interactive()
                                : .regular.interactive(),
                            in: .capsule
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Toggle User Agent")

                    Spacer(minLength: 0)

                    Button {
                        browserManager.newTab(urlString: nil, select: true)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 32, height: 30)
                            .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("New Browser Tab")

                    devToolsToggleButton
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .background(.bar)
    }

    private var addressBarCapsule: some View {
        let tab = activeTab
        let isLoading = tab?.isLoading ?? false
        let progress = tab?.estimatedProgress ?? 0

        return HStack(spacing: 6) {
            leadingAddressIcon

            TextField("Search Google or enter localhost / URL", text: $addressText)
                .font(.subheadline)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.webSearch)
                .submitLabel(.go)
                .focused($isAddressFieldFocused)
                .onSubmit {
                    submitAddressBar()
                }

            if isAddressFieldFocused && !addressText.isEmpty {
                Button {
                    addressText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Address")
            }

            Button {
                if isLoading {
                    browserManager.stopLoading()
                } else {
                    browserManager.reload()
                }
            } label: {
                Image(systemName: isLoading ? "xmark" : "arrow.clockwise")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .disabled((tab?.urlString.isEmpty ?? true) && !isLoading)
            .accessibilityLabel(isLoading ? "Stop Loading" : "Reload")
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .glassEffect(.regular.interactive(), in: .capsule)
        .overlay(alignment: .bottom) {
            if isLoading {
                GeometryReader { geo in
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: max(12, geo.size.width * min(max(progress, 0.05), 1.0)), height: 2)
                        .animation(.easeInOut(duration: 0.2), value: progress)
                }
                .frame(height: 2)
                .padding(.horizontal, 14)
                .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private var leadingAddressIcon: some View {
        if let tab = activeTab, !tab.urlString.isEmpty {
            if tab.isLocalhost {
                Image(systemName: "server.rack")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.green)
                    .accessibilityLabel("Localhost")
            } else if tab.isSecure {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Secure HTTPS")
            } else {
                Image(systemName: "globe")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.orange)
            }
        } else {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }

    private var devToolsToggleButton: some View {
        let errorCount = activeTab?.errorConsoleCount ?? 0
        return Button {
            withAnimation(.snappy(duration: 0.22)) {
                showDevTools.toggle()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "wrench.and.screwdriver")
                    .font(.system(size: 12, weight: .semibold))
                Text("DevTools")
                    .font(.caption2.weight(.semibold))
                if errorCount > 0 {
                    Text(errorCount > 99 ? "99+" : "\(errorCount)")
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.red, in: Capsule())
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 30)
            .foregroundStyle(showDevTools ? Color.accentColor : Color.primary)
            .glassEffect(
                showDevTools
                    ? .regular.tint(.accentColor.opacity(0.22)).interactive()
                    : .regular.interactive(),
                in: .capsule
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(errorCount > 0 ? "DevTools, \(errorCount) errors" : "DevTools")
    }

    private var overflowMenuButton: some View {
        let hasURL = !(activeTab?.urlString.isEmpty ?? true)
        let isAlreadyBookmarked = activeTab.map { browserManager.isBookmarked(urlString: $0.urlString) } ?? false

        return Menu {
            Button {
                browserManager.newTab(urlString: nil, select: true)
            } label: {
                Label("New Tab", systemImage: "plus.rectangle")
            }

            Button {
                showBookmarksSheet = true
            } label: {
                Label("Bookmarks", systemImage: "book")
            }

            if hasURL {
                Button {
                    if let currentURL = activeTab?.urlString,
                       isAlreadyBookmarked,
                       let match = browserManager.bookmarks.first(where: { $0.url.caseInsensitiveCompare(currentURL) == .orderedSame }) {
                        browserManager.removeBookmark(id: match.id)
                    } else {
                        browserManager.addBookmark()
                    }
                } label: {
                    Label(
                        isAlreadyBookmarked ? "Remove Bookmark" : "Add Bookmark",
                        systemImage: isAlreadyBookmarked ? "bookmark.slash" : "bookmark.fill"
                    )
                }
            }

            Divider()

            if let url = currentShareURL {
                if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                    Button {
                        UIApplication.shared.open(url)
                    } label: {
                        Label("Open in Safari", systemImage: "safari")
                    }
                }

                Button {
                    showShareSheet = true
                } label: {
                    Label("Share URL", systemImage: "square.and.arrow.up")
                }
            }

            Divider()

            Button(role: .destructive) {
                activeTab?.clearDevTools()
                replHistory.removeAll()
            } label: {
                Label("Clear DevTools", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 34, height: 34)
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .accessibilityLabel("Browser Menu")
    }

    // MARK: - Localhost Loopback Pills & Multi-Tab Strip

    private var loopbackAndTabsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(forwardedTCPPorts, id: \.self) { port in
                        let loopbackURL = "http://127.0.0.1:\(port.number)"
                        Button {
                            navigateTo(loopbackURL)
                        } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(linuxManager.isRunning ? Color.green : Color.orange)
                                    .frame(width: 6, height: 6)
                                Text("127.0.0.1:\(port.number)")
                                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .glassEffect(.regular.tint(.green.opacity(0.16)).interactive(), in: .capsule)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open forwarded port \(port.number)")
                    }

                    if !forwardedTCPPorts.isEmpty && browserManager.tabs.count > 1 {
                        Divider()
                            .frame(height: 16)
                    }

                    if browserManager.tabs.count > 1 {
                        ForEach(browserManager.tabs) { tab in
                            tabPill(for: tab)
                        }

                        Button {
                            browserManager.newTab(urlString: nil, select: true)
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .bold))
                                .frame(width: 26, height: 26)
                                .glassEffect(.regular.interactive(), in: .circle)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("New Tab")
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .background(.bar)
    }

    private func tabPill(for tab: LCLinuxBrowserTabModel) -> some View {
        let isSelected = (tab.id == activeTab?.id)
        return HStack(spacing: 5) {
            Button {
                browserManager.activeTabId = tab.id
            } label: {
                HStack(spacing: 4) {
                    if tab.isLoading {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: tab.isLocalhost ? "server.rack" : "globe")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(tab.isLocalhost ? .green : .secondary)
                    }
                    Text(tab.displayTitle)
                        .font(.caption.weight(isSelected ? .semibold : .medium))
                        .lineLimit(1)
                        .frame(maxWidth: 120, alignment: .leading)
                }
            }
            .buttonStyle(.plain)

            Button {
                browserManager.closeTab(id: tab.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .padding(3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close tab \(tab.displayTitle)")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
        .glassEffect(
            isSelected ? .regular.tint(.accentColor.opacity(0.22)) : .regular,
            in: .capsule
        )
    }

    // MARK: - Error Banner

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button("Retry") {
                browserManager.reload()
            }
            .font(.caption.weight(.semibold))
            Button {
                activeTab?.lastError = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12))
    }

    // MARK: - Start Page Overlay

    private var startPageOverlay: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Linux Workspace Browser", systemImage: "globe")
                        .font(.title3.weight(.bold))
                    Text("Preview forwarded localhost servers, inspect live JS Console & Network traffic, or browse the web.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 8)

                if !forwardedTCPPorts.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Forwarded Linux Ports")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                            ForEach(forwardedTCPPorts, id: \.self) { port in
                                let url = "http://127.0.0.1:\(port.number)"
                                Button {
                                    navigateTo(url)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "bolt.horizontal.circle.fill")
                                            .font(.title3)
                                            .foregroundStyle(linuxManager.isRunning ? .green : .orange)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("Port :\(port.number)")
                                                .font(.subheadline.weight(.semibold))
                                            Text("127.0.0.1:\(port.number)")
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(12)
                                    .glassEffect(.regular.tint(.green.opacity(0.12)).interactive(), in: .rect(cornerRadius: 14))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Bookmarks")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Manage") {
                            showBookmarksSheet = true
                        }
                        .font(.caption.weight(.semibold))
                    }

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                        ForEach(browserManager.bookmarks) { bookmark in
                            let isLoopback = URL(string: bookmark.url)?.host.map(LCLinuxBrowserTabModel.isLoopbackHost) ?? false
                            Button {
                                navigateTo(bookmark.url)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: isLoopback ? "server.rack" : "bookmark.fill")
                                        .font(.subheadline)
                                        .foregroundStyle(isLoopback ? .green : .accentColor)
                                        .frame(width: 24)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(bookmark.title)
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(1)
                                        Text(bookmark.url.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: ""))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(12)
                                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 14))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if !browserManager.recentURLs.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Recent")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Clear") {
                                browserManager.clearRecentURLs()
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }

                        VStack(spacing: 6) {
                            ForEach(browserManager.recentURLs.prefix(8), id: \.self) { recent in
                                Button {
                                    navigateTo(recent)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "clock")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text(recent)
                                            .font(.caption.monospaced())
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer()
                                        Image(systemName: "arrow.up.left")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9)
                                    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 12))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding(16)
        }
        .background(Color(.systemBackground))
    }

    // MARK: - Collapsible DevTools Inspector Drawer

    private func devToolsDrawer(for tab: LCLinuxBrowserTabModel) -> some View {
        VStack(spacing: 0) {
            Divider()

            HStack(spacing: 8) {
                Picker("DevTools Panel", selection: $selectedDevToolsTab) {
                    ForEach(LCBrowserDevToolsTab.allCases) { panel in
                        Text(devToolsSegmentTitle(panel, tab: tab)).tag(panel)
                    }
                }
                .pickerStyle(.segmented)

                if selectedDevToolsTab != .repl {
                    Button {
                        copyCurrentDevToolsPanel(tab: tab)
                    } label: {
                        Image(systemName: copiedFeedback ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("Copy Logs")
                }

                Button {
                    clearCurrentDevToolsPanel(tab: tab)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Clear Panel")

                Button {
                    withAnimation(.snappy(duration: 0.22)) {
                        showDevTools = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Close DevTools")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider()

            Group {
                switch selectedDevToolsTab {
                case .console:
                    consoleInspectorList(entries: tab.consoleLogs)
                case .network:
                    networkInspectorList(entries: tab.networkLogs)
                case .repl:
                    replInspectorView(tab: tab)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(.ultraThinMaterial)
        .glassEffect(.regular, in: .rect(cornerRadius: 0))
    }

    private func devToolsSegmentTitle(_ panel: LCBrowserDevToolsTab, tab: LCLinuxBrowserTabModel) -> String {
        switch panel {
        case .console:
            return tab.consoleLogs.isEmpty ? "Console" : "Console (\(tab.consoleLogs.count))"
        case .network:
            return tab.networkLogs.isEmpty ? "Network" : "Network (\(tab.networkLogs.count))"
        case .repl:
            return "REPL"
        }
    }

    @ViewBuilder
    private func consoleInspectorList(entries: [LCBrowserConsoleEntry]) -> some View {
        if entries.isEmpty {
            ContentUnavailableView {
                Label("No Console Logs", systemImage: "text.alignleft")
                    .font(.subheadline)
            } description: {
                Text("console.log, warn, error, and uncaught exceptions appear here.")
                    .font(.caption)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(entries.reversed()) { entry in
                        HStack(alignment: .top, spacing: 6) {
                            Text(entry.level.rawValue.uppercased())
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(consoleLevelColor(entry.level))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(consoleLevelColor(entry.level).opacity(0.14), in: RoundedRectangle(cornerRadius: 4))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.message)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(entry.level == .error ? .red : .primary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                HStack(spacing: 6) {
                                    Text(entry.timestamp, format: .dateTime.hour().minute().second())
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                    if !entry.source.isEmpty {
                                        Text(entry.source)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            entry.level == .error
                                ? Color.red.opacity(0.06)
                                : (entry.level == .warn ? Color.orange.opacity(0.06) : Color.clear)
                        )
                        Divider()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func networkInspectorList(entries: [LCBrowserNetworkEntry]) -> some View {
        if entries.isEmpty {
            ContentUnavailableView {
                Label("No Network Requests", systemImage: "network")
                    .font(.subheadline)
            } description: {
                Text("fetch() and XMLHttpRequest traffic appears here.")
                    .font(.caption)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(entries.reversed()) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(entry.method)
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.primary)

                                Text(entry.status == 0 ? "ERR" : "\(entry.status)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(networkStatusColor(entry.status))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(networkStatusColor(entry.status).opacity(0.14), in: RoundedRectangle(cornerRadius: 4))

                                Text(entry.kind.rawValue.uppercased())
                                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.secondary)

                                Spacer()

                                Text("\(entry.durationMs) ms")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }

                            Text(entry.url)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .textSelection(.enabled)

                            if let err = entry.error, !err.isEmpty {
                                Text(err)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.red)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        Divider()
                    }
                }
            }
        }
    }

    private func replInspectorView(tab: LCLinuxBrowserTabModel) -> some View {
        VStack(spacing: 0) {
            if replHistory.isEmpty {
                ContentUnavailableView {
                    Label("JavaScript REPL", systemImage: "chevron.left.forwardslash.chevron.right")
                        .font(.subheadline)
                } description: {
                    Text("Evaluate JavaScript live against \(tab.displayTitle).")
                        .font(.caption)
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(replHistory.reversed()) { item in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("> \(item.expression)")
                                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                Text(item.output)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(item.isError ? .red : .primary)
                                    .textSelection(.enabled)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            Divider()
                        }
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                Text(">")
                    .font(.system(.subheadline, design: .monospaced).weight(.bold))
                    .foregroundStyle(Color.accentColor)

                TextField("document.title", text: $replInput)
                    .font(.system(.caption, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.send)
                    .onSubmit {
                        runREPLExpression()
                    }

                Button {
                    runREPLExpression()
                } label: {
                    if isEvaluatingREPL {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "play.fill")
                            .font(.caption.weight(.bold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(replInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isEvaluatingREPL)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        }
    }

    // MARK: - Actions & Helpers

    private func syncAddressFieldFromActiveTab() {
        addressText = activeTab?.urlString ?? ""
    }

    private func submitAddressBar() {
        let query = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        isAddressFieldFocused = false
        navigateTo(query)
    }

    private func navigateTo(_ input: String) {
        browserManager.navigate(input, inTabId: activeTab?.id)
        if let updated = browserManager.activeTab?.urlString {
            addressText = updated
        }
    }

    private func runREPLExpression() {
        let expr = replInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expr.isEmpty else { return }
        let targetTabId = activeTab?.id
        replInput = ""
        isEvaluatingREPL = true
        Task { @MainActor in
            defer { isEvaluatingREPL = false }
            do {
                let output = try await browserManager.evaluateJavaScript(expr, tabId: targetTabId)
                replHistory.append(LCBrowserREPLEntry(expression: expr, output: output, isError: false))
            } catch {
                replHistory.append(LCBrowserREPLEntry(expression: expr, output: error.localizedDescription, isError: true))
            }
        }
    }

    private func copyCurrentDevToolsPanel(tab: LCLinuxBrowserTabModel) {
        let text: String
        switch selectedDevToolsTab {
        case .console:
            text = tab.consoleLogs.map { "[\($0.level.rawValue.uppercased())] \($0.message)" }.joined(separator: "\n")
        case .network:
            text = tab.networkLogs.map { "\($0.method) \($0.status) \($0.durationMs)ms \($0.url)" }.joined(separator: "\n")
        case .repl:
            text = replHistory.map { "> \($0.expression)\n\($0.output)" }.joined(separator: "\n")
        }
        guard !text.isEmpty else { return }
        UIPasteboard.general.string = text
        copiedFeedback = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            copiedFeedback = false
        }
    }

    private func clearCurrentDevToolsPanel(tab: LCLinuxBrowserTabModel) {
        switch selectedDevToolsTab {
        case .console:
            tab.clearConsole()
        case .network:
            tab.clearNetwork()
        case .repl:
            replHistory.removeAll()
        }
    }

    private func consoleLevelColor(_ level: LCBrowserConsoleLevel) -> Color {
        switch level {
        case .log: return .primary
        case .info: return .blue
        case .warn: return .orange
        case .error: return .red
        case .debug: return .secondary
        }
    }

    private func networkStatusColor(_ status: Int) -> Color {
        switch status {
        case 200..<300: return .green
        case 300..<400: return .blue
        case 400..<600, 0: return .red
        default: return .secondary
        }
    }

    private var jsDialogTitle: String {
        guard let dialog = activeTab?.pendingJSAlert else { return "Page Alert" }
        return dialog.origin.isEmpty ? "Page Alert" : dialog.origin
    }

    private var jsDialogPresentedBinding: Binding<Bool> {
        Binding(
            get: { activeTab?.pendingJSAlert != nil },
            set: { isPresented in
                if !isPresented {
                    activeTab?.dismissPendingJSDialog()
                }
            }
        )
    }
}

// MARK: - Bookmarks Sheet

private struct LCLinuxBrowserBookmarksSheet: View {
    @Environment(\.dismiss) private var dismiss
    let browserManager: LCLinuxBrowserManager
    let onSelectURL: (String) -> Void

    @State private var newTitle = ""
    @State private var newURL = ""
    @State private var showAddSection = false

    var body: some View {
        NavigationStack {
            List {
                if let active = browserManager.activeTab, !active.urlString.isEmpty {
                    Section {
                        Button {
                            browserManager.addBookmark(title: active.displayTitle, url: active.urlString)
                        } label: {
                            Label("Bookmark Current Page", systemImage: "bookmark.fill")
                        }
                    }
                }

                if showAddSection {
                    Section("New Bookmark") {
                        TextField("Title", text: $newTitle)
                        TextField("URL (e.g. http://127.0.0.1:8000)", text: $newURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        Button("Save Bookmark") {
                            browserManager.addBookmark(title: newTitle, url: newURL)
                            newTitle = ""
                            newURL = ""
                            showAddSection = false
                        }
                        .disabled(newURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                Section("Bookmarks") {
                    if browserManager.bookmarks.isEmpty {
                        Text("No bookmarks saved yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(browserManager.bookmarks) { bookmark in
                            Button {
                                onSelectURL(bookmark.url)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bookmark.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(bookmark.url)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    browserManager.removeBookmark(id: bookmark.id)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Bookmarks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        withAnimation {
                            showAddSection.toggle()
                        }
                    } label: {
                        Image(systemName: showAddSection ? "minus" : "plus")
                    }
                    .accessibilityLabel("Add Bookmark")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}
