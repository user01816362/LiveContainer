//
//  LCLinuxBrowserTab.swift
//  LiveContainerSwiftUI
//
//  Native iOS 27 Liquid Glass Browser tab for the Linux Workspace Hub with
//  persistent multi-tab WKWebView hosting, 1-tap localhost loopback pills for
//  forwarded Linux ports, collapsible DevTools drawer, bookmarks sheet,
//  safe JS dialog bridging, and Ask Agent float integration.
//

import SwiftUI
import SwiptermKit
import UIKit
import WebKit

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

// MARK: - Main Browser Tab View

struct LCLinuxBrowserTab: View {
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var sharedModel: SharedModel
    let onDismissHub: () -> Void

    private let browserManager = LCLinuxBrowserManager.shared
    private let linuxManager = LCLinuxWorkspaceManager.shared

    @State private var addressText: String = ""
    @FocusState private var isAddressFieldFocused: Bool

    @State private var showDevTools = false
    @State private var selectedDevToolsTab: LCBrowserDevToolsTab = .console

    @State private var showBookmarksSheet = false
    @State private var showShareSheet = false

    @State private var presentedJSDialog: LCBrowserPendingJSDialog?
    @State private var isJSDialogPresented = false
    @State private var jsPromptInput = ""

    private var activeTab: LCLinuxBrowserTabModel? {
        browserManager.activeTab
    }

    private var forwardedTCPPorts: [ContainerPort] {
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
                    LCLinuxBrowserDevToolsDrawer(
                        tab: tab,
                        browserManager: browserManager,
                        selectedTab: $selectedDevToolsTab,
                        onClose: {
                            withAnimation(.snappy(duration: 0.22)) {
                                showDevTools = false
                            }
                        }
                    )
                    .frame(height: max(220, min(geometry.size.height * 0.38, 400)))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .background(Color(uiColor: .systemBackground))
        }
        .overlay(alignment: .bottom) {
            if let notice = browserManager.noticeMessage, !notice.isEmpty {
                Text(notice)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, 12)
                    .transition(.opacity)
            }
        }
        .task(id: browserManager.noticeMessage) {
            guard browserManager.noticeMessage != nil else { return }
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled else { return }
            browserManager.noticeMessage = nil
        }
        .onAppear {
            browserManager.ensureInitialTab()
            syncAddressFieldFromActiveTab()
            syncPendingJSDialogFromActiveTab()
        }
        .onChange(of: browserManager.activeTabId) { _, _ in
            syncAddressFieldFromActiveTab()
            syncPendingJSDialogFromActiveTab()
        }
        .onChange(of: activeTab?.urlString ?? "") { _, newValue in
            if !isAddressFieldFocused {
                addressText = newValue
            }
        }
        .onChange(of: activeTab?.pendingJSAlert?.id) { _, _ in
            syncPendingJSDialogFromActiveTab()
        }
        .onChange(of: isJSDialogPresented) { _, isPresented in
            guard !isPresented, let remaining = presentedJSDialog else { return }
            // Defer one MainActor turn so tapping OK/Cancel resolves the dialog
            // before any fallback cancellation can run.
            Task { @MainActor in
                if presentedJSDialog?.id == remaining.id {
                    remaining.cancelIfNeeded()
                    presentedJSDialog = nil
                    if activeTab?.pendingJSAlert?.id == remaining.id {
                        activeTab?.pendingJSAlert = nil
                    }
                }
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
            isPresented: $isJSDialogPresented,
            presenting: presentedJSDialog
        ) { dialog in
            switch dialog.kind {
            case .alert:
                Button("OK") {
                    dialog.resolveAlert()
                    clearResolvedJSDialog(dialog)
                }
            case .confirm:
                Button("Cancel", role: .cancel) {
                    dialog.resolveConfirm(false)
                    clearResolvedJSDialog(dialog)
                }
                Button("OK") {
                    dialog.resolveConfirm(true)
                    clearResolvedJSDialog(dialog)
                }
            case .prompt:
                TextField("Enter value", text: $jsPromptInput)
                Button("Cancel", role: .cancel) {
                    dialog.resolvePrompt(nil)
                    clearResolvedJSDialog(dialog)
                }
                Button("OK") {
                    dialog.resolvePrompt(jsPromptInput)
                    clearResolvedJSDialog(dialog)
                }
            }
        } message: { dialog in
            Text(dialog.message)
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
                            .frame(minWidth: 38, minHeight: 38)
                            .contentShape(Circle())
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
                            .frame(minWidth: 38, minHeight: 38)
                            .contentShape(Circle())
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
                            .font(.system(size: 14, weight: .semibold))
                            .frame(minWidth: 40, minHeight: 38)
                            .contentShape(Rectangle())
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
                            .font(.system(size: 14, weight: .semibold))
                            .frame(minWidth: 40, minHeight: 38)
                            .contentShape(Rectangle())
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
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .frame(minHeight: 38)
                        .contentShape(Rectangle())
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
                            .font(.system(size: 14, weight: .semibold))
                            .frame(minWidth: 40, minHeight: 38)
                            .contentShape(Rectangle())
                            .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .opacity(browserManager.isAtTabLimit ? 0.5 : 1)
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
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 38, minHeight: 38)
                        .contentShape(Rectangle())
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
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 38, minHeight: 38)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled((tab?.urlString.isEmpty ?? true) && !isLoading)
            .accessibilityLabel(isLoading ? "Stop Loading" : "Reload")
        }
        .padding(.leading, 10)
        .padding(.trailing, 2)
        .frame(minHeight: 38)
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
            .padding(.horizontal, 10)
            .frame(minHeight: 38)
            .contentShape(Rectangle())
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
                        openURL(url)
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
            } label: {
                Label("Clear DevTools", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .semibold))
                .frame(minWidth: 38, minHeight: 38)
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .accessibilityLabel("Browser Menu")
    }

    // MARK: - Localhost Loopback Pills & Multi-Tab Strip

    private var loopbackAndTabsStrip: some View {
        ScrollView(.horizontal) {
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
                                .font(.system(size: 12, weight: .bold))
                                .frame(minWidth: 36, minHeight: 36)
                                .contentShape(Circle())
                                .glassEffect(.regular.interactive(), in: .circle)
                        }
                        .buttonStyle(.plain)
                        .opacity(browserManager.isAtTabLimit ? 0.5 : 1)
                        .accessibilityLabel("New Tab")
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .scrollIndicators(.hidden)
        .background(.bar)
    }

    private func tabPill(for tab: LCLinuxBrowserTabModel) -> some View {
        let isSelected = (tab.id == activeTab?.id)
        return HStack(spacing: 5) {
            Button {
                browserManager.selectTab(id: tab.id)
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
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 28, minHeight: 28)
                    .contentShape(Rectangle())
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
                    .frame(minWidth: 36, minHeight: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss Error")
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
        .background(Color(uiColor: .systemBackground))
    }

    // MARK: - Actions & JS Dialog Helpers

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

    private func syncPendingJSDialogFromActiveTab() {
        guard let dialog = activeTab?.pendingJSAlert else {
            isJSDialogPresented = false
            presentedJSDialog = nil
            jsPromptInput = ""
            return
        }

        if presentedJSDialog?.id != dialog.id {
            presentedJSDialog = dialog
            if case .prompt(let defaultText) = dialog.kind {
                jsPromptInput = defaultText ?? ""
            } else {
                jsPromptInput = ""
            }
        }
        isJSDialogPresented = true
    }

    private func clearResolvedJSDialog(_ dialog: LCBrowserPendingJSDialog) {
        if presentedJSDialog?.id == dialog.id {
            presentedJSDialog = nil
        }
        if activeTab?.pendingJSAlert?.id == dialog.id {
            activeTab?.pendingJSAlert = nil
        }
        isJSDialogPresented = false
        jsPromptInput = ""
    }

    private var jsDialogTitle: String {
        guard let dialog = presentedJSDialog else { return "Page Alert" }
        return dialog.origin.isEmpty ? "Page Alert" : dialog.origin
    }
}
