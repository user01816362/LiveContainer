//
//  LCAgentOverlayWindow.swift
//  LiveContainerSwiftUI
//
//  Pass-through floating UIWindow hosting the Live AI Agent overlay above
//  full-screen Multitask guest apps and Debug Studio without stealing keyboard
//  focus or blocking touches outside the visible pill/card region.
//

import UIKit

@MainActor
@objc(LCAgentOverlayWindow)
public final class LCAgentOverlayWindow: UIWindow {
    /// Window-coordinate frame of the currently visible interactive overlay surface
    /// (collapsed pill or expanded floating card). Touches outside this rect pass
    /// directly through to the guest app underneath unless a modal sheet/menu is active.
    var interactiveFrameInWindow: CGRect = .zero

    /// Whether the overlay is currently in its expanded floating card state.
    var isOverlayExpanded: Bool = false

    /// Called when the user begins interacting with a text input or modal inside the
    /// expanded overlay so key-window status can be acquired on demand.
    var onRequestKeyWindowForInput: (() -> Void)?

    public override init(windowScene: UIWindowScene) {
        super.init(windowScene: windowScene)
        configureWindowDefaults()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureWindowDefaults()
    }

    private func configureWindowDefaults() {
        windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 25)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = false
    }

    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01 else {
            return nil
        }

        // When a SwiftUI sheet, popover, alert, or context menu is presented from the overlay
        // window, allow UIKit's standard hit-testing across the modal presentation surface.
        if hasActiveModalPresentation(from: rootViewController) || hasAuxiliaryModalSubview(containing: point) {
            return super.hitTest(point, with: event)
        }

        guard !interactiveFrameInWindow.isEmpty else {
            return nil
        }

        // Slight hit tolerance around the pill / floating card without encroaching on guest UI.
        let hitPadding: CGFloat = isOverlayExpanded ? 0 : -4
        let hitRect = interactiveFrameInWindow.insetBy(dx: hitPadding, dy: hitPadding)
        guard hitRect.contains(point) else {
            return nil
        }

        guard let hitView = super.hitTest(point, with: event) else {
            return nil
        }

        // Never capture taps on the transparent root container if no interactive subview matched
        // while collapsed.
        if !isOverlayExpanded, hitView === self {
            return nil
        }

        return hitView
    }

    public override func sendEvent(_ event: UIEvent) {
        if isOverlayExpanded,
           !isKeyWindow,
           event.type == .touches,
           let touches = event.allTouches,
           touches.contains(where: { $0.phase == .began && Self.shouldAcquireKeyWindow(for: $0.view) }) {
            onRequestKeyWindowForInput?()
        }
        super.sendEvent(event)
    }

    private func hasActiveModalPresentation(from controller: UIViewController?) -> Bool {
        guard let controller else { return false }
        if let presented = controller.presentedViewController, !presented.isBeingDismissed {
            return true
        }
        for child in controller.children {
            if hasActiveModalPresentation(from: child) {
                return true
            }
        }
        return false
    }

    private func hasAuxiliaryModalSubview(containing point: CGPoint) -> Bool {
        let rootView = rootViewController?.view
        for subview in subviews where subview !== rootView {
            guard !subview.isHidden, subview.alpha > 0.01, subview.isUserInteractionEnabled else {
                continue
            }
            if subview.frame.contains(point) {
                return true
            }
        }
        return false
    }

    private static func shouldAcquireKeyWindow(for view: UIView?) -> Bool {
        var cursor = view
        while let current = cursor {
            if current is UITextView || current is UITextField || current is UISearchBar {
                return true
            }
            if current is UITextInput {
                return true
            }
            let className = NSStringFromClass(type(of: current))
            if className.contains("TextField") || className.contains("TextEditor") || className.contains("UIText") {
                return true
            }
            cursor = current.superview
        }
        return false
    }
}
