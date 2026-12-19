//
//  LCLinuxTerminalSurfaceView.swift
//  LiveContainerSwiftUI
//
//  Metal-backed Ghostty terminal surface for LiveContainer's Linux Workspace.
//  Wraps a custom `UITerminalView` subclass with hardware-keyboard-aware Liquid
//  Glass accessory bar, spacebar floating cursor navigation, multiline paste
//  guard, live Ghostty theme/font syncing, and safe dismantle/teardown.
//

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

// MARK: - Pending Paste Confirmation Model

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
        coordinator.teardown(view: view)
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

        func teardown(view: LCLinuxGhosttyView) {
            let isCurrentView = (handle.terminalView === view || handle.terminalView == nil)
            if outputBound && isCurrentView {
                session.detachOutputHandler()
            }
            outputBound = false

            inMemorySession?.setOutputBacklogHandler(highWater: 256 * 1024, lowWater: 64 * 1024, nil)
            view.delegate = nil
            view.onRequestMultilinePaste = nil
            view.setStickyModifierChangeHandler(nil)
            view.stopAccessoryRepeating()

            if handle.terminalView === view {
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

    private var accessoryBarStorage: LCLinuxTerminalAccessoryBar?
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

    func stopAccessoryRepeating() {
        accessoryBarStorage?.stopAllRepeating()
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
        if let existing = accessoryBarStorage {
            return existing
        }
        let created = LCLinuxTerminalAccessoryBar(terminalView: self)
        accessoryBarStorage = created
        return created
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
