//
//  LCAgentOverlayWindow.swift
//  LiveContainerSwiftUI
//
//  Pass-through overlay host view mounted directly inside LiveContainer's
//  primary host UIWindow so the Live AI Agent pill/window floats cleanly above
//  Multitask guest apps without a second full-screen UIWindow swallowing
//  dock, toolbar, or guest touches, while capturing 100% of touches in true
//  full-screen mode.
//

import UIKit

/// Visual & hit-testing presentation mode for the Live AI Agent overlay.
enum LCAgentOverlayMode: Equatable, Sendable {
    case minimized
    case floating
    case fullscreen
}

/// Minimal compatibility stub preserved for existing window-filtering checks
/// (`AppDelegate`, `LCUtils`, `MultitaskDockManager`, `DecoratedAppSceneViewController`).
@MainActor
@objc(LCAgentOverlayWindow)
public final class LCAgentOverlayWindow: UIWindow {}

/// Single-window pass-through host view for the Live AI Agent floating overlay.
/// Only claims touches inside `interactiveFrameInWindow` in minimized/floating
/// modes, letting all other touches pass straight through to the Multitask Dock,
/// top Window Toolbar, and guest `_UISceneHostingView`. In full-screen mode,
/// captures 100% of touches across `bounds`.
@MainActor
final class LCAgentOverlayHostView: UIView {
    /// Window-coordinate frame of the currently visible interactive overlay surface
    /// (minimized pill or floating window).
    var interactiveFrameInWindow: CGRect = .zero

    /// Current presentation mode driving hit-testing behavior.
    var overlayMode: LCAgentOverlayMode = .minimized

    /// Compatibility bridge for callers inspecting expanded state.
    var isOverlayExpanded: Bool {
        get { overlayMode != .minimized }
        set { overlayMode = newValue ? .floating : .minimized }
    }

    /// Invoked whenever the host window's safe-area insets change.
    var onSafeAreaInsetsChanged: ((UIEdgeInsets) -> Void)?

    private var lastReportedSafeAreaInsets: UIEdgeInsets?

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureDefaults()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureDefaults()
    }

    private func configureDefaults() {
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = false
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        notifySafeAreaInsetsIfChanged()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        notifySafeAreaInsetsIfChanged()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        notifySafeAreaInsetsIfChanged()
    }

    private func notifySafeAreaInsetsIfChanged() {
        guard let onSafeAreaInsetsChanged else { return }
        let current = window?.safeAreaInsets ?? safeAreaInsets
        if let last = lastReportedSafeAreaInsets, last == current {
            return
        }
        lastReportedSafeAreaInsets = current
        onSafeAreaInsetsChanged(current)
    }

    private func hitRectInSelf() -> CGRect {
        if overlayMode == .fullscreen {
            return bounds
        }

        guard !interactiveFrameInWindow.isEmpty else {
            return .zero
        }
        let rectInSelf: CGRect
        if let window {
            rectInSelf = convert(interactiveFrameInWindow, from: window)
        } else {
            rectInSelf = interactiveFrameInWindow
        }
        switch overlayMode {
        case .fullscreen:
            return bounds
        case .minimized:
            return rectInSelf.insetBy(dx: -10, dy: -10)
        case .floating:
            return rectInSelf.insetBy(dx: -8, dy: -8)
        }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard !isHidden, alpha > 0.01, isUserInteractionEnabled else {
            return false
        }

        let hitRect = hitRectInSelf()
        guard !hitRect.isEmpty else {
            return false
        }

        if hitRect.contains(point) {
            return true
        }

        // When tapping outside the floating window, release any active composer
        // keyboard while passing the touch straight through to the underlying
        // guest app or host chrome.
        if overlayMode == .floating,
           event?.type == .touches,
           Self.containsFirstResponder(in: self) {
            endEditing(true)
        }

        return false
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01, isUserInteractionEnabled else {
            return nil
        }

        guard self.point(inside: point, with: event) else {
            return nil
        }

        let hitView = super.hitTest(point, with: event)
        if overlayMode == .fullscreen {
            return hitView ?? self
        }

        guard let hitView, hitView !== self else {
            return nil
        }

        return hitView
    }

    private static func containsFirstResponder(in view: UIView) -> Bool {
        if view.isFirstResponder {
            return true
        }
        for subview in view.subviews {
            if containsFirstResponder(in: subview) {
                return true
            }
        }
        return false
    }
}
