//
//  LCLinuxTerminalSurfaceView.swift
//  LiveContainerSwiftUI
//
//  Metal-backed Ghostty terminal surface for LiveContainer's Linux Workspace.
//  Wraps a custom `UITerminalView` subclass with hardware-keyboard-aware Liquid
//  Glass accessory bar, press-and-hold auto-repeat arrows, spacebar floating
//  cursor navigation, multiline paste guard, live Ghostty theme/font syncing,
//  and a sleek URL action sheet with CoreImage QR code preview.
//

import CoreImage
import CoreImage.CIFilterBuiltins
import GhosttyTerminal
import GhosttyTheme
import Observation
import SwiftUI
import UIKit

#if canImport(GameController)
import GameController
#endif

// MARK: - Shared Ghostty Controller

@MainActor
final class LCLinuxGhosttyControllerStore {
    static let shared = LCLinuxGhosttyControllerStore()

    let controller: TerminalController
    private var lastAppliedTheme: TerminalTheme?
    private var lastAppliedConfig: TerminalConfiguration?
    private var lastAppliedColorScheme: TerminalColorScheme?

    private init() {
        let initialTheme = TerminalTheme(light: .alabaster, dark: .afterglow)
        self.controller = TerminalController(configuration: .default, theme: initialTheme)
        self.lastAppliedTheme = initialTheme
    }

    func apply(preferences: LCLinuxTerminalPreferences, colorScheme: ColorScheme) {
        let lightDef = GhosttyThemeCatalog.theme(named: preferences.lightThemeName)
        let darkDef = GhosttyThemeCatalog.theme(named: preferences.darkThemeName)

        let lightConfig = lightDef?.toTerminalConfiguration() ?? .alabaster
        let darkConfig = darkDef?.toTerminalConfiguration() ?? .afterglow
        let theme = TerminalTheme(light: lightConfig, dark: darkConfig)

        if theme != lastAppliedTheme {
            _ = controller.setTheme(theme)
            lastAppliedTheme = theme
        }

        let clampedFontSize = Float(min(max(preferences.fontSize, 8), 28))
        let trimmedFamily = preferences.fontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
        let config = TerminalConfiguration { builder in
            if !trimmedFamily.isEmpty && trimmedFamily != "System Monospace" {
                builder.withFontFamily(trimmedFamily)
            }
            builder.withFontSize(clampedFontSize)
            builder.withWindowPaddingX(6)
            builder.withWindowPaddingY(4)
        }

        if config != lastAppliedConfig {
            _ = controller.setTerminalConfiguration(config)
            lastAppliedConfig = config
        }

        let ghosttyScheme: TerminalColorScheme = (colorScheme == .dark) ? .dark : .light
        if ghosttyScheme != lastAppliedColorScheme {
            controller.setColorScheme(ghosttyScheme)
            lastAppliedColorScheme = ghosttyScheme
        }
    }

    func resolvedBackgroundColor(
        preferences: LCLinuxTerminalPreferences,
        colorScheme: ColorScheme
    ) -> Color {
        let name = (colorScheme == .dark) ? preferences.darkThemeName : preferences.lightThemeName
        if let hex = GhosttyThemeCatalog.theme(named: name)?.background {
            return Color(lcHex: hex)
        }
        return colorScheme == .dark ? Color(lcHex: "212121") : Color(lcHex: "F7F7F7")
    }
}

// MARK: - Imperative Terminal Handle

@MainActor
@Observable
final class LCLinuxTerminalSurfaceHandle {
    weak var terminalView: LCLinuxGhosttyView?
    var isSearching: Bool = false
    var totalMatches: Int? = nil
    var selectedMatch: Int? = nil
    var isBacklogged: Bool = false
    var lastFontSizeApplied: Double? = nil

    func focus() {
        _ = terminalView?.acquireProgrammaticFocus()
    }

    func startSearch() {
        isSearching = true
        _ = terminalView?.performBindingAction("start_search")
    }

    func search(_ query: String) {
        let trimmed = query
        if !isSearching {
            isSearching = true
            _ = terminalView?.performBindingAction("start_search")
        }
        _ = terminalView?.performBindingAction("search:\(trimmed)")
    }

    func navigateNext() {
        _ = terminalView?.performBindingAction("navigate_search:next")
    }

    func navigatePrevious() {
        _ = terminalView?.performBindingAction("navigate_search:previous")
    }

    func endSearch() {
        isSearching = false
        totalMatches = nil
        selectedMatch = nil
        _ = terminalView?.performBindingAction("end_search")
    }

    func applyFontSize(_ size: Double) {
        let clamped = min(max(size, 8), 28)
        guard lastFontSizeApplied != clamped else { return }
        lastFontSizeApplied = clamped
        _ = terminalView?.performBindingAction("set_font_size:\(Float(clamped))")
    }

    func paste(text: String) {
        _ = terminalView?.paste(text: text)
    }

    func sendKey(_ key: TerminalKey, modifiers: TerminalInputModifiers = []) {
        _ = terminalView?.sendKey(key, modifiers: modifiers)
    }
}

// MARK: - Pending Paste & URL Sheet Models

private struct LCLinuxPendingPaste: Identifiable {
    let id = UUID()
    let text: String
    let confirmationRequest: TerminalClipboardConfirmationRequest?

    var lineCount: Int {
        max(1, text.components(separatedBy: .newlines).count)
    }

    var previewText: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 220 {
            return trimmed
        }
        return String(trimmed.prefix(220)) + "…"
    }
}

private struct LCLinuxTappedURLItem: Identifiable {
    let id = UUID()
    let rawString: String
    let url: URL?
}

// MARK: - SwiftUI Surface Wrapper

struct LCLinuxTerminalSurfaceView: View {
    @Environment(\.colorScheme) private var colorScheme

    let session: LCLinuxTerminalSession
    let handle: LCLinuxTerminalSurfaceHandle
    let isActive: Bool
    let preferences: LCLinuxTerminalPreferences

    @State private var pendingPaste: LCLinuxPendingPaste?
    @State private var tappedURLItem: LCLinuxTappedURLItem?

    var body: some View {
        LCLinuxGhosttyRepresentable(
            session: session,
            handle: handle,
            isActive: isActive,
            preferences: preferences,
            colorScheme: colorScheme,
            onRequestMultilinePaste: { text, request in
                pendingPaste = LCLinuxPendingPaste(text: text, confirmationRequest: request)
            },
            onOpenURL: { rawURL in
                let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                tappedURLItem = LCLinuxTappedURLItem(rawString: trimmed, url: URL(string: trimmed))
            }
        )
        .background(
            LCLinuxGhosttyControllerStore.shared.resolvedBackgroundColor(
                preferences: preferences,
                colorScheme: colorScheme
            )
        )
        .alert("Paste Multiple Lines?", item: $pendingPaste) { item in
            Button("Paste \(item.lineCount) Lines") {
                if let request = item.confirmationRequest {
                    request.respond(allow: true)
                } else {
                    handle.paste(text: item.text)
                }
            }
            Button("Cancel", role: .cancel) {
                item.confirmationRequest?.respond(allow: false)
            }
        } message: { item in
            Text("This clipboard text contains \(item.lineCount) lines and may execute commands immediately:\n\n\(item.previewText)")
        }
        .sheet(item: $tappedURLItem) { item in
            LCLinuxURLActionSheet(item: item)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }
}

// MARK: - UIViewRepresentable Bridge

private struct LCLinuxGhosttyRepresentable: UIViewRepresentable {
    let session: LCLinuxTerminalSession
    let handle: LCLinuxTerminalSurfaceHandle
    let isActive: Bool
    let preferences: LCLinuxTerminalPreferences
    let colorScheme: ColorScheme
    let onRequestMultilinePaste: (String, TerminalClipboardConfirmationRequest?) -> Void
    let onOpenURL: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            session: session,
            handle: handle,
            onRequestMultilinePaste: onRequestMultilinePaste,
            onOpenURL: onOpenURL
        )
    }

    func makeUIView(context: Context) -> LCLinuxGhosttyView {
        let store = LCLinuxGhosttyControllerStore.shared
        store.apply(preferences: preferences, colorScheme: colorScheme)

        let view = LCLinuxGhosttyView(frame: .zero)
        view.controller = store.controller
        view.delegate = context.coordinator
        view.showsAccessoryBar = preferences.showAccessoryBar
        view.confirmMultilinePaste = preferences.confirmMultilinePaste
        view.onRequestMultilinePaste = { [weak coordinator = context.coordinator] text in
            coordinator?.onRequestMultilinePaste(text, nil)
        }

        let inMemorySession = context.coordinator.makeOrReuseInMemorySession()
        view.configuration = TerminalSurfaceOptions(
            backend: .inMemory(inMemorySession),
            fontSize: nil,
            scrollBehavior: .settlesOnRow
        )
        view.setSurfaceVisible(isActive)

        handle.terminalView = view
        handle.lastFontSizeApplied = preferences.fontSize
        context.coordinator.bindOutputIfNeeded()
        return view
    }

    func updateUIView(_ view: LCLinuxGhosttyView, context: Context) {
        context.coordinator.onRequestMultilinePaste = onRequestMultilinePaste
        context.coordinator.onOpenURL = onOpenURL

        let store = LCLinuxGhosttyControllerStore.shared
        store.apply(preferences: preferences, colorScheme: colorScheme)

        if view.showsAccessoryBar != preferences.showAccessoryBar {
            view.showsAccessoryBar = preferences.showAccessoryBar
        }
        view.confirmMultilinePaste = preferences.confirmMultilinePaste

        handle.terminalView = view
        handle.applyFontSize(preferences.fontSize)

        if context.coordinator.lastVisibleState != isActive {
            context.coordinator.lastVisibleState = isActive
            view.setSurfaceVisible(isActive)
        }
    }

    static func dismantleUIView(_ view: LCLinuxGhosttyView, coordinator: Coordinator) {
        view.setSurfaceVisible(false)
        coordinator.teardown()
    }

    @MainActor
    final class Coordinator: NSObject,
        TerminalSurfaceTitleDelegate,
        TerminalSurfacePwdDelegate,
        TerminalSurfaceOpenURLHandlingDelegate,
        TerminalSurfaceClipboardConfirmationDelegate,
        TerminalSurfaceSearchDelegate
    {
        let session: LCLinuxTerminalSession
        let handle: LCLinuxTerminalSurfaceHandle
        var onRequestMultilinePaste: (String, TerminalClipboardConfirmationRequest?) -> Void
        var onOpenURL: (String) -> Void

        var lastVisibleState: Bool?
        private var inMemorySession: InMemoryTerminalSession?
        private var outputBound = false

        init(
            session: LCLinuxTerminalSession,
            handle: LCLinuxTerminalSurfaceHandle,
            onRequestMultilinePaste: @escaping (String, TerminalClipboardConfirmationRequest?) -> Void,
            onOpenURL: @escaping (String) -> Void
        ) {
            self.session = session
            self.handle = handle
            self.onRequestMultilinePaste = onRequestMultilinePaste
            self.onOpenURL = onOpenURL
        }

        func makeOrReuseInMemorySession() -> InMemoryTerminalSession {
            if let existing = inMemorySession {
                return existing
            }
            let created = InMemoryTerminalSession(
                write: { [weak targetSession = session] data in
                    Task { @MainActor in
                        targetSession?.sendInput(data)
                    }
                },
                resize: { [weak targetSession = session] viewport in
                    Task { @MainActor in
                        targetSession?.resize(columns: viewport.columns, rows: viewport.rows)
                    }
                },
                suppressesPixelOnlyResizes: true
            )
            created.setOutputBacklogHandler(highWater: 256 * 1024, lowWater: 64 * 1024) { [weak targetHandle = handle] backlogged in
                Task { @MainActor in
                    targetHandle?.isBacklogged = backlogged
                }
            }
            inMemorySession = created
            return created
        }

        func bindOutputIfNeeded() {
            guard !outputBound, let inMemorySession else { return }
            outputBound = true
            session.attachOutputHandler { data in
                inMemorySession.receive(data)
            }
        }

        func teardown() {
            inMemorySession?.setOutputBacklogHandler(highWater: 256 * 1024, lowWater: 64 * 1024, nil)
            if handle.terminalView != nil {
                handle.terminalView = nil
            }
        }

        // MARK: TerminalSurfaceTitleDelegate

        func terminalDidChangeTitle(_ title: String) {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                session.title = trimmed
            }
        }

        // MARK: TerminalSurfacePwdDelegate

        func terminalDidChangeWorkingDirectory(_ path: String) {
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                session.workingDirectory = trimmed
            }
        }

        // MARK: TerminalSurfaceOpenURLHandlingDelegate

        func terminalShouldHandleOpenURL(_ url: String, kind: TerminalOpenURLKind) -> Bool {
            onOpenURL(url)
            return true
        }

        // MARK: TerminalSurfaceClipboardConfirmationDelegate

        func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardConfirmationRequest) {
            if request.kind == .paste {
                onRequestMultilinePaste(request.contents, request)
            } else {
                request.respond(allow: true)
            }
        }

        // MARK: TerminalSurfaceSearchDelegate

        func terminalDidStartSearch(needle: String?) {
            handle.isSearching = true
        }

        func terminalDidEndSearch() {
            handle.isSearching = false
            handle.totalMatches = nil
            handle.selectedMatch = nil
        }

        func terminalDidUpdateSearchTotal(_ total: Int?) {
            handle.totalMatches = total
        }

        func terminalDidUpdateSearchSelected(_ selected: Int?) {
            handle.selectedMatch = selected
        }
    }
}

// MARK: - Custom UITerminalView Subclass

@MainActor
final class LCLinuxGhosttyView: UITerminalView {
    var showsAccessoryBar: Bool = true {
        didSet {
            if oldValue != showsAccessoryBar {
                reloadInputViews()
            }
        }
    }

    var confirmMultilinePaste: Bool = true
    var onRequestMultilinePaste: ((String) -> Void)?

    private lazy var customAccessoryBar = LCLinuxTerminalAccessoryBar(terminalView: self)
    nonisolated(unsafe) private var keyboardObservers: [NSObjectProtocol] = []

    // Spacebar floating cursor state
    private var floatingCursorAnchor: CGPoint?
    private let floatingCursorStep: CGFloat = 14
    private let floatingCursorFeedback = UISelectionFeedbackGenerator()

    private var isHardwareKeyboardAttached: Bool {
        #if canImport(GameController)
        return GCKeyboard.coalesced != nil
        #else
        return false
        #endif
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        installHardwareKeyboardObservers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        for observer in keyboardObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func installHardwareKeyboardObservers() {
        #if canImport(GameController)
        let center = NotificationCenter.default
        let connect = center.addObserver(
            forName: .GCKeyboardDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reloadInputViews()
            }
        }
        let disconnect = center.addObserver(
            forName: .GCKeyboardDidDisconnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reloadInputViews()
            }
        }
        keyboardObservers = [connect, disconnect]
        #endif
    }

    // MARK: - Writing Tools Disabled

    @objc var writingToolsBehavior: UIWritingToolsBehavior {
        get { .none }
        set {}
    }

    // MARK: - Hardware-Keyboard-Aware Liquid Glass Accessory Bar

    override var inputAccessoryView: UIView? {
        guard showsAccessoryBar, !isHardwareKeyboardAttached else {
            return nil
        }
        return customAccessoryBar
    }

    // MARK: - Multiline Paste Confirmation Guard

    @IBAction override func paste(_ sender: Any?) {
        if let text = UIPasteboard.general.string,
           confirmMultilinePaste,
           isMultiline(text) {
            onRequestMultilinePaste?(text)
            return
        }
        super.paste(sender)
    }

    func performGuardedPaste() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        if confirmMultilinePaste, isMultiline(text) {
            onRequestMultilinePaste?(text)
            return
        }
        _ = paste(text: text)
    }

    private func isMultiline(_ text: String) -> Bool {
        text.contains("\n") || text.contains("\r")
    }

    // MARK: - Spacebar Floating Cursor -> Arrow Keystrokes

    @objc func beginFloatingCursor(at point: CGPoint) {
        floatingCursorAnchor = point
        floatingCursorFeedback.prepare()
    }

    @objc func updateFloatingCursor(at point: CGPoint) {
        guard var anchor = floatingCursorAnchor else {
            floatingCursorAnchor = point
            return
        }

        let dx = point.x - anchor.x
        let dy = point.y - anchor.y
        var emitted = false

        if abs(dx) >= floatingCursorStep {
            let steps = Int(abs(dx) / floatingCursorStep)
            let key: TerminalKey = dx > 0 ? .arrowRight : .arrowLeft
            for _ in 0..<min(steps, 6) {
                _ = sendKey(key)
            }
            anchor.x += CGFloat(steps) * floatingCursorStep * (dx > 0 ? 1 : -1)
            emitted = true
        }

        if abs(dy) >= floatingCursorStep {
            let steps = Int(abs(dy) / floatingCursorStep)
            let key: TerminalKey = dy > 0 ? .arrowDown : .arrowUp
            for _ in 0..<min(steps, 6) {
                _ = sendKey(key)
            }
            anchor.y += CGFloat(steps) * floatingCursorStep * (dy > 0 ? 1 : -1)
            emitted = true
        }

        if emitted {
            floatingCursorAnchor = anchor
            floatingCursorFeedback.selectionChanged()
        }
    }

    @objc func endFloatingCursor() {
        floatingCursorAnchor = nil
    }
}

// MARK: - Liquid Glass Terminal Accessory Bar with Auto-Repeat Arrows

@MainActor
private final class LCLinuxTerminalAccessoryBar: UIView {
    private static let barHeight: CGFloat = 50
    private static let buttonSize: CGFloat = 34
    private static let preferredHeight: CGFloat = 58

    private weak var terminalView: LCLinuxGhosttyView?
    private let glassView: UIVisualEffectView
    private let scrollView = UIScrollView()
    private let stackView = UIStackView()
    private var modifierButtons: [(TerminalPublicStickyModifier, UIButton)] = []

    init(terminalView: LCLinuxGhosttyView) {
        self.terminalView = terminalView
        let glassEffect = UIGlassEffect(style: .regular)
        glassEffect.isInteractive = true
        self.glassView = UIVisualEffectView(effect: glassEffect)

        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: Self.preferredHeight))
        autoresizingMask = .flexibleWidth
        setupLayout()
        buildButtons()

        terminalView.setStickyModifierChangeHandler { [weak self] in
            self?.refreshModifierStyles()
        }
        refreshModifierStyles()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: Self.preferredHeight)
    }

    private func setupLayout() {
        backgroundColor = .clear

        glassView.translatesAutoresizingMaskIntoConstraints = false
        glassView.clipsToBounds = true
        glassView.layer.cornerCurve = .continuous
        glassView.layer.cornerRadius = Self.barHeight / 2
        addSubview(glassView)

        NSLayoutConstraint.activate([
            glassView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            glassView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            glassView.topAnchor.constraint(equalTo: topAnchor),
            glassView.heightAnchor.constraint(equalToConstant: Self.barHeight)
        ])

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        glassView.contentView.addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: glassView.contentView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: glassView.contentView.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: glassView.contentView.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: glassView.contentView.bottomAnchor)
        ])

        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.axis = .horizontal
        stackView.alignment = .center
        stackView.spacing = 6
        scrollView.addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 10),
            stackView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -10),
            stackView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            stackView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            stackView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor)
        ])
    }

    private func buildButtons() {
        // Primary control keys
        stackView.addArrangedSubview(makeKeyButton(title: "Esc", symbol: nil, accessibility: "Escape") { [weak self] in
            _ = self?.terminalView?.sendKey(.escape)
        })
        stackView.addArrangedSubview(makeKeyButton(title: nil, symbol: "arrow.right.to.line", accessibility: "Tab") { [weak self] in
            _ = self?.terminalView?.sendKey(.tab)
        })
        stackView.addArrangedSubview(makeModifierButton(title: "Ctrl", modifier: .ctrl))
        stackView.addArrangedSubview(makeModifierButton(title: "Alt", modifier: .alt))
        stackView.addArrangedSubview(makeModifierButton(title: "Cmd", modifier: .command))

        stackView.addArrangedSubview(makeDivider())

        // Press-and-hold auto-repeat arrow keys
        stackView.addArrangedSubview(makeRepeatingArrowButton(symbol: "chevron.left", accessibility: "Left Arrow", key: .arrowLeft))
        stackView.addArrangedSubview(makeRepeatingArrowButton(symbol: "chevron.up", accessibility: "Up Arrow", key: .arrowUp))
        stackView.addArrangedSubview(makeRepeatingArrowButton(symbol: "chevron.down", accessibility: "Down Arrow", key: .arrowDown))
        stackView.addArrangedSubview(makeRepeatingArrowButton(symbol: "chevron.right", accessibility: "Right Arrow", key: .arrowRight))

        stackView.addArrangedSubview(makeDivider())

        // Quick shell punctuation
        for symbol in ["|", "/", "-", "~", "_", ":", "$"] {
            stackView.addArrangedSubview(makeKeyButton(title: symbol, symbol: nil, accessibility: symbol) { [weak self] in
                self?.terminalView?.insertText(symbol)
            })
        }

        stackView.addArrangedSubview(makeDivider())

        // Guarded paste + dismiss keyboard
        stackView.addArrangedSubview(makeKeyButton(title: nil, symbol: "doc.on.clipboard", accessibility: "Paste") { [weak self] in
            self?.terminalView?.performGuardedPaste()
        })
        stackView.addArrangedSubview(makeKeyButton(title: nil, symbol: "keyboard.chevron.compact.down", accessibility: "Dismiss Keyboard") { [weak self] in
            self?.terminalView?.resignFirstResponder()
        })
    }

    private func makeDivider() -> UIView {
        let dot = UIView()
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.backgroundColor = .secondaryLabel.withAlphaComponent(0.35)
        dot.layer.cornerRadius = 2.5
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 5),
            dot.heightAnchor.constraint(equalToConstant: 5)
        ])
        return dot
    }

    private func makeKeyButton(
        title: String?,
        symbol: String?,
        accessibility: String,
        action: @escaping () -> Void
    ) -> UIButton {
        let button = UIButton(type: .system)
        configurePillButton(button, title: title, symbol: symbol, accessibility: accessibility)
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }

    private func makeModifierButton(
        title: String,
        modifier: TerminalPublicStickyModifier
    ) -> UIButton {
        let button = UIButton(type: .system)
        configurePillButton(button, title: title, symbol: nil, accessibility: title)
        button.addAction(UIAction { [weak self] _ in
            self?.terminalView?.toggleStickyModifier(modifier)
            self?.refreshModifierStyles()
        }, for: .touchUpInside)
        modifierButtons.append((modifier, button))
        return button
    }

    private func makeRepeatingArrowButton(
        symbol: String,
        accessibility: String,
        key: TerminalKey
    ) -> UIButton {
        let button = LCLinuxRepeatingAccessoryButton { [weak self] in
            _ = self?.terminalView?.sendKey(key)
        }
        configurePillButton(button, title: nil, symbol: symbol, accessibility: accessibility)
        return button
    }

    private func configurePillButton(
        _ button: UIButton,
        title: String?,
        symbol: String?,
        accessibility: String
    ) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.layer.cornerRadius = Self.buttonSize / 2
        button.layer.cornerCurve = .continuous
        button.clipsToBounds = true
        button.tintColor = .label
        button.backgroundColor = UIColor.secondarySystemFill
        button.accessibilityLabel = accessibility

        if let symbol {
            let config = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            button.setImage(UIImage(systemName: symbol, withConfiguration: config), for: .normal)
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: Self.buttonSize),
                button.heightAnchor.constraint(equalToConstant: Self.buttonSize)
            ])
        } else if let title {
            var config = UIButton.Configuration.plain()
            config.baseForegroundColor = .label
            config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 9, bottom: 0, trailing: 9)
            config.attributedTitle = AttributedString(
                title,
                attributes: AttributeContainer([
                    .font: UIFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)
                ])
            )
            button.configuration = config
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.buttonSize),
                button.heightAnchor.constraint(equalToConstant: Self.buttonSize)
            ])
        }
    }

    private func refreshModifierStyles() {
        for (modifier, button) in modifierButtons {
            let state = terminalView?.stickyActivation(for: modifier) ?? .inactive
            switch state {
            case .inactive:
                button.backgroundColor = UIColor.secondarySystemFill
                button.tintColor = .label
                button.configuration?.baseForegroundColor = .label
                button.layer.borderWidth = 0
            case .armed:
                button.backgroundColor = UIColor.tintColor
                button.tintColor = .white
                button.configuration?.baseForegroundColor = .white
                button.layer.borderWidth = 0
            case .locked:
                button.backgroundColor = UIColor.tintColor
                button.tintColor = .white
                button.configuration?.baseForegroundColor = .white
                button.layer.borderWidth = 2
                button.layer.borderColor = UIColor.white.withAlphaComponent(0.75).cgColor
            }
        }
    }
}

/// UIButton subclass supporting press-and-hold auto-repeat for terminal arrows.
@MainActor
private final class LCLinuxRepeatingAccessoryButton: UIButton {
    private let onFire: () -> Void
    private var initialDelayTask: Task<Void, Never>?
    private var repeatTimer: Timer?

    init(onFire: @escaping () -> Void) {
        self.onFire = onFire
        super.init(frame: .zero)
        addTarget(self, action: #selector(handleTouchDown), for: .touchDown)
        addTarget(self, action: #selector(handleTouchEnd), for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            stopRepeating()
        }
    }

    @objc private func handleTouchDown() {
        stopRepeating()
        onFire()
        initialDelayTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(340))
            guard !Task.isCancelled, let self, self.isHighlighted else { return }
            self.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.065, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isHighlighted else {
                        self?.stopRepeating()
                        return
                    }
                    self.onFire()
                }
            }
        }
    }

    @objc private func handleTouchEnd() {
        stopRepeating()
    }

    private func stopRepeating() {
        initialDelayTask?.cancel()
        initialDelayTask = nil
        repeatTimer?.invalidate()
        repeatTimer = nil
    }
}

// MARK: - URL Action Sheet with CoreImage QR Code Preview

private struct LCLinuxURLActionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let item: LCLinuxTappedURLItem

    @State private var showInAppSafari = false
    @State private var copied = false

    private var canOpenInAppSafari: Bool {
        guard let scheme = item.url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private var qrImage: UIImage? {
        LCLinuxQRCodeRenderer.generate(from: item.rawString)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Link") {
                    VStack(alignment: .leading, spacing: 6) {
                        if let host = item.url?.host, !host.isEmpty {
                            Text(host)
                                .font(.headline)
                        }
                        Text(item.rawString)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }

                Section("Actions") {
                    Button {
                        UIPasteboard.general.string = item.rawString
                        copied = true
                    } label: {
                        Label(copied ? "Copied to Clipboard" : "Copy Link", systemImage: copied ? "checkmark.circle.fill" : "doc.on.doc")
                    }

                    if canOpenInAppSafari, item.url != nil {
                        Button {
                            showInAppSafari = true
                        } label: {
                            Label("Open in In-App Safari", systemImage: "safari")
                        }
                    }

                    if let url = item.url {
                        Button {
                            UIApplication.shared.open(url)
                            dismiss()
                        } label: {
                            Label("Open Externally", systemImage: "arrow.up.forward.app")
                        }
                    }
                }

                if let qrImage {
                    Section("QR Code") {
                        HStack {
                            Spacer()
                            Image(uiImage: qrImage)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 180, height: 180)
                                .padding(12)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .accessibilityLabel("QR code for \(item.rawString)")
                            Spacer()
                        }
                        .padding(.vertical, 6)
                    }
                }
            }
            .navigationTitle("Terminal Link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showInAppSafari) {
                if let url = item.url {
                    SafariView(url: .constant(url))
                        .ignoresSafeArea()
                }
            }
        }
    }
}

private enum LCLinuxQRCodeRenderer {
    private static let context = CIContext()

    static func generate(from string: String) -> UIImage? {
        guard let data = string.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

// MARK: - Hex Color Helper

extension Color {
    init(lcHex hex: String) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count >= 6,
              let value = UInt64(cleaned.prefix(6), radix: 16) else {
            self = .black
            return
        }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        self = Color(red: r, green: g, blue: b)
    }
}
