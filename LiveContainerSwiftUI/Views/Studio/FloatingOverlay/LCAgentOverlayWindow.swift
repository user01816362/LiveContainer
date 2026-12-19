//
//  LCAgentOverlayWindow.swift
//  LiveContainerSwiftUI
//
//  Pass-through overlay host view mounted directly inside LiveContainer's
//  primary host UIWindow so the Live AI Agent pill/card floats cleanly above
//  Multitask guest apps without a second full-screen UIWindow swallowing
//  dock, toolbar, or guest touches.
//

import UIKit

/// Minimal compatibility stub preserved for existing window-filtering checks
/// (`AppDelegate`, `LCUtils`, `MultitaskDockManager`, `DecoratedAppSceneViewController`).
@MainActor
@objc(LCAgentOverlayWindow)
public final class LCAgentOverlayWindow: UIWindow {}

/// Single-window pass-through host view for the Live AI Agent floating overlay.
/// Only claims touches inside `interactiveFrameInWindow`, letting all other
/// touches pass straight through to the Multitask Dock, top Window Toolbar,
/// and guest `_UISceneHostingView`.
@MainActor
final class LCAgentOverlayHostView: UIView {
    /// Window-coordinate frame of the currently visible interactive overlay surface
    /// (collapsed pill or expanded floating card).
    var interactiveFrameInWindow: CGRect = .zero

    /// Whether the overlay is currently in its expanded floating card state.
    var isOverlayExpanded: Bool = false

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

    private func hitRectInSelf() -> CGRect {
        guard !interactiveFrameInWindow.isEmpty else {
            return .zero
        }
        let rectInSelf: CGRect
        if let window {
            rectInSelf = convert(interactiveFrameInWindow, from: window)
        } else {
            rectInSelf = interactiveFrameInWindow
        }
        return isOverlayExpanded ? rectInSelf : rectInSelf.insetBy(dx: -6, dy: -6)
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

        // When tapping above/outside the expanded floating card, release any
        // active composer keyboard while passing the touch straight through
        // to the underlying guest app or host chrome.
        if isOverlayExpanded,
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

        guard let hitView = super.hitTest(point, with: event) else {
            return nil
        }

        if hitView === self {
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
