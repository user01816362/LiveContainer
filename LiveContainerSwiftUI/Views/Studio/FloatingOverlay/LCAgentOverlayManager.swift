//
//  LCAgentOverlayManager.swift
//  LiveContainerSwiftUI
//
//  Coordinates the three-mode Liquid Glass AI Agent overlay lifecycle
//  (minimized pill, scalable floating window, true full screen) inside
//  LiveContainer's primary host window, pass-through hit-testing bounds,
//  live window safe-area propagation, and automatic hiding whenever the
//  full Studio Hub sheet is presented.
//

import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class LCAgentOverlayManager {
    static let shared = LCAgentOverlayManager()

    private(set) var isPresented: Bool = false
    private(set) var mode: LCAgentOverlayMode = .minimized
    var isExpanded: Bool { mode != .minimized }
    private(set) var isUserPinnedFloating: Bool = false
    private(set) var appName: String? = nil
    private(set) var bundleID: String? = nil
    private(set) var pid: Int32? = nil
    private(set) var isTemporarilyHiddenForStudio: Bool = false

    /// Live host window safe-area insets propagated directly from UIKit so
    /// SwiftUI views ignoring container safe area still clamp cleanly around
    /// the Dynamic Island, status bar, and Home Indicator.
    private(set) var windowSafeAreaInsets: EdgeInsets = .init()

    /// Persistent scalable floating window geometry preserved across
    /// `.floating` ↔ `.fullscreen` and `.minimized` transitions.
    var savedFloatingSize: CGSize? = nil
    var savedFloatingCenter: CGPoint? = nil

    /// Partial voice dictation transcript handed off from the collapsed pill
    /// when the user taps to expand into the floating chat composer.
    var pendingComposerDraft: String? = nil

    @ObservationIgnored private var overlayHostView: LCAgentOverlayHostView?
    @ObservationIgnored private var hostingController: UIHostingController<AnyView>?
    @ObservationIgnored private weak var attachedWindow: UIWindow?

    private init() {}

    // MARK: - Public Contract

    func showOverlay(forAppName: String?, bundleID: String?, pid: Int32?) {
        self.appName = forAppName
        self.bundleID = bundleID
        self.pid = pid
        self.isPresented = true

        ensureOverlayAttached()
        applyHostViewVisibility()
        bringToFrontIfNeeded()
    }

    func enterUniversalFloatingMode(startExpanded: Bool = false) {
        isUserPinnedFloating = true
        isPresented = true
        let targetMode: LCAgentOverlayMode = startExpanded ? .floating : .minimized
        mode = targetMode
        if !DataManager.shared.model.isStudioPresented {
            isTemporarilyHiddenForStudio = false
        }

        ensureOverlayAttached()
        overlayHostView?.overlayMode = targetMode
        applyHostViewVisibility()
        if targetMode != .minimized {
            acquireKeyWindowForInput()
        }
        bringToFrontIfNeeded()

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            self?.bringToFrontIfNeeded()
        }
    }

    func exitFloatingMode() {
        isUserPinnedFloating = false
        hideOverlay()
    }

    func handleGuestSessionEnded() {
        appName = nil
        bundleID = nil
        pid = nil

        if !isUserPinnedFloating {
            hideOverlay()
        } else {
            applyHostViewVisibility()
            bringToFrontIfNeeded()
        }
    }

    func hideOverlay() {
        isPresented = false
        mode = .minimized
        isUserPinnedFloating = false
        appName = nil
        bundleID = nil
        pid = nil
        pendingComposerDraft = nil

        releaseKeyWindowToPrimaryHost()
        detachOverlayHierarchy()
    }

    func setMode(_ newMode: LCAgentOverlayMode) {
        if newMode != .minimized && !isPresented {
            isPresented = true
            ensureOverlayAttached()
        }

        let previousMode = mode
        mode = newMode
        overlayHostView?.overlayMode = newMode

        if newMode == .minimized {
            if previousMode != .minimized {
                releaseKeyWindowToPrimaryHost()
            }
            applyHostViewVisibility()
        } else {
            applyHostViewVisibility()
            acquireKeyWindowForInput()
        }
    }

    func setExpanded(_ expanded: Bool) {
        setMode(expanded ? .floating : .minimized)
    }

    func toggleFullScreen() {
        setMode(mode == .fullscreen ? .floating : .fullscreen)
    }

    func bringToFrontIfNeeded() {
        guard isPresented, !isTemporarilyHiddenForStudio, !DataManager.shared.model.isStudioPresented else {
            return
        }
        ensureOverlayAttached()
        guard let hostView = overlayHostView else { return }
        if hostView.isHidden {
            hostView.isHidden = false
        }
        if let window = hostView.window ?? attachedWindow ?? primaryHostWindow() {
            if hostView.frame != window.bounds {
                hostView.frame = window.bounds
            }
            updateWindowSafeAreaInsets(
                window.safeAreaInsets,
                layoutDirection: hostView.effectiveUserInterfaceLayoutDirection
            )
            bringHostViewToFrontIfSafe(hostView, in: window)
        }
    }

    // MARK: - Session & Studio Coordination

    func updateSessionContext(appName: String?, bundleID: String?, pid: Int32?) {
        if let appName {
            self.appName = appName
        }
        if let bundleID {
            self.bundleID = bundleID
        }
        if let pid {
            self.pid = pid
        }
    }

    func setTemporarilyHiddenForStudio(_ hidden: Bool) {
        guard isTemporarilyHiddenForStudio != hidden else { return }
        isTemporarilyHiddenForStudio = hidden
        if hidden {
            releaseKeyWindowToPrimaryHost()
        }
        applyHostViewVisibility()
        if !hidden && isPresented {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                self?.bringToFrontIfNeeded()
            }
        }
    }

    func updateInteractiveFrame(_ frame: CGRect, for expectedMode: LCAgentOverlayMode) {
        guard mode == expectedMode else { return }
        overlayHostView?.interactiveFrameInWindow = frame
    }

    /// Ensures LiveContainer's primary host window is key when interacting with
    /// the expanded composer or presenting a sheet from the overlay.
    func acquireKeyWindowForInput() {
        guard isPresented, !isTemporarilyHiddenForStudio, isExpanded else {
            return
        }
        if let window = attachedWindow ?? primaryHostWindow(), !window.isKeyWindow {
            window.makeKey()
        }
    }

    /// Dismisses any keyboard active inside the floating overlay host view
    /// without disrupting the underlying guest app.
    func releaseKeyWindowToPrimaryHost() {
        overlayHostView?.endEditing(true)
    }

    func openFullStudio() {
        setMode(.minimized)
        releaseKeyWindowToPrimaryHost()

        DataManager.shared.model.openStudio(section: .agent)
    }

    // MARK: - Single-Window Overlay Plumbing

    private func updateWindowSafeAreaInsets(
        _ uiInsets: UIEdgeInsets,
        layoutDirection: UIUserInterfaceLayoutDirection
    ) {
        let converted = layoutDirection == .rightToLeft
            ? EdgeInsets(
                top: uiInsets.top,
                leading: uiInsets.right,
                bottom: uiInsets.bottom,
                trailing: uiInsets.left
            )
            : EdgeInsets(
                top: uiInsets.top,
                leading: uiInsets.left,
                bottom: uiInsets.bottom,
                trailing: uiInsets.right
            )

        if windowSafeAreaInsets != converted {
            windowSafeAreaInsets = converted
        }
    }

    private func ensureOverlayAttached() {
        guard let primaryWindow = primaryHostWindow() else { return }

        if let existingHostView = overlayHostView,
           existingHostView.superview === primaryWindow,
           attachedWindow === primaryWindow {
            if existingHostView.frame != primaryWindow.bounds {
                existingHostView.frame = primaryWindow.bounds
            }
            existingHostView.overlayMode = mode
            updateWindowSafeAreaInsets(
                primaryWindow.safeAreaInsets,
                layoutDirection: existingHostView.effectiveUserInterfaceLayoutDirection
            )
            return
        }

        detachOverlayHierarchy()

        let hostView = LCAgentOverlayHostView(frame: primaryWindow.bounds)
        hostView.overlayMode = mode
        updateWindowSafeAreaInsets(
            primaryWindow.safeAreaInsets,
            layoutDirection: primaryWindow.effectiveUserInterfaceLayoutDirection
        )
        hostView.onSafeAreaInsetsChanged = { [weak self, weak hostView] insets in
            guard let self else { return }
            let direction = hostView?.effectiveUserInterfaceLayoutDirection ?? .leftToRight
            self.updateWindowSafeAreaInsets(insets, layoutDirection: direction)
        }

        let rootView = AnyView(
            LCAgentFloatingOverlayView()
                .scrollEdgeEffectStyle(.soft, for: .top)
                .environmentObject(DataManager.shared.model)
        )
        let host = UIHostingController(rootView: rootView)
        host.view.backgroundColor = .clear
        host.view.isOpaque = false
        host.safeAreaRegions = .all

        // Mount `host.view` inside `hostView` without attaching `host` as a child of
        // `primaryWindow.rootViewController` (mirroring MultitaskDockManager).
        // `hostView` is added directly onto `primaryWindow` as a sibling of `rootVC.view`
        // and any fullScreenCover `UITransitionView`; calling `rootVC.addChild(host)`
        // causes UIKit to raise `UIViewControllerHierarchyInconsistency` on `addSubview`.
        hostView.addSubview(host.view)
        host.view.frame = hostView.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]

        primaryWindow.addSubview(hostView)
        bringHostViewToFrontIfSafe(hostView, in: primaryWindow)

        self.overlayHostView = hostView
        self.hostingController = host
        self.attachedWindow = primaryWindow
    }

    private func detachOverlayHierarchy() {
        if let host = hostingController {
            if host.presentedViewController != nil {
                host.dismiss(animated: false)
            }
            if host.parent != nil {
                host.willMove(toParent: nil)
                host.view.removeFromSuperview()
                host.removeFromParent()
            } else {
                host.view.removeFromSuperview()
            }
            hostingController = nil
        }
        if let hostView = overlayHostView {
            hostView.onSafeAreaInsetsChanged = nil
            hostView.overlayMode = .minimized
            hostView.interactiveFrameInWindow = .zero
            hostView.isHidden = true
            hostView.removeFromSuperview()
            overlayHostView = nil
        }
        attachedWindow = nil
    }

    private func applyHostViewVisibility() {
        let shouldShow = isPresented && !isTemporarilyHiddenForStudio && !DataManager.shared.model.isStudioPresented
        if shouldShow {
            ensureOverlayAttached()
            guard let hostView = overlayHostView else { return }
            hostView.overlayMode = mode
            if hostView.isHidden {
                hostView.isHidden = false
            }
            if let window = hostView.window ?? attachedWindow ?? primaryHostWindow() {
                if hostView.frame != window.bounds {
                    hostView.frame = window.bounds
                }
                updateWindowSafeAreaInsets(
                    window.safeAreaInsets,
                    layoutDirection: hostView.effectiveUserInterfaceLayoutDirection
                )
                bringHostViewToFrontIfSafe(hostView, in: window)
            }
        } else if let hostView = overlayHostView {
            hostView.endEditing(true)
            if !hostView.isHidden {
                hostView.isHidden = true
            }
        }
    }

    private func bringHostViewToFrontIfSafe(_ hostView: LCAgentOverlayHostView, in window: UIWindow) {
        let model = DataManager.shared.model
        if model.isStudioPresented {
            return
        }
        if let overlayPresented = hostingController?.presentedViewController, !overlayPresented.isBeingDismissed {
            return
        }
        // Keep the floating overlay above LCBuilderHubView, LCLinuxHubView (and Framed Debug Studio) fullScreenCover
        // UITransitionViews, while avoiding covering unrelated system alerts or nested modal sheets.
        if let presented = window.rootViewController?.presentedViewController, !presented.isBeingDismissed {
            if model.isBuilderPresented || model.isLinuxWorkspacePresented || model.activeDebugApp != nil {
                if let nested = presented.presentedViewController, !nested.isBeingDismissed {
                    return
                }
                window.bringSubviewToFront(hostView)
                return
            }
            return
        }
        window.bringSubviewToFront(hostView)
    }

    private func activeWindowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
    }

    func primaryHostWindow(in preferredScene: UIWindowScene? = nil) -> UIWindow? {
        if let scene = preferredScene ?? activeWindowScene() {
            if let normal = scene.windows.first(where: {
                !($0 is LCAgentOverlayWindow) && !$0.isHidden && $0.windowLevel == .normal && $0.rootViewController != nil
            }) {
                return normal
            }
            if let fallback = scene.windows.first(where: {
                !($0 is LCAgentOverlayWindow) && $0.rootViewController != nil
            }) {
                return fallback
            }
        }

        return UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: { !($0 is LCAgentOverlayWindow) && !$0.isHidden && $0.rootViewController != nil })
    }
}
