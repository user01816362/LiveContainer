//
//  LCAgentOverlayManager.swift
//  LiveContainerSwiftUI
//
//  Coordinates the floating Liquid Glass AI Agent overlay window lifecycle,
//  pass-through hit-testing bounds, safe key-window acquisition/restoration,
//  and automatic hiding whenever the full Studio Hub sheet is presented.
//

import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class LCAgentOverlayManager {
    static let shared = LCAgentOverlayManager()

    private(set) var isPresented: Bool = false
    private(set) var isExpanded: Bool = false
    var isFullHeightCard: Bool = false
    private(set) var appName: String? = nil
    private(set) var bundleID: String? = nil
    private(set) var pid: Int32? = nil
    private(set) var isTemporarilyHiddenForStudio: Bool = false

    @ObservationIgnored private var overlayWindow: LCAgentOverlayWindow?
    @ObservationIgnored private var hostingController: UIHostingController<AnyView>?

    private init() {}

    // MARK: - Public Contract

    func showOverlay(forAppName: String?, bundleID: String?, pid: Int32?) {
        self.appName = forAppName
        self.bundleID = bundleID
        self.pid = pid
        self.isPresented = true

        ensureWindowAttached()
        applyWindowVisibility()
    }

    func hideOverlay() {
        isPresented = false
        isExpanded = false
        isFullHeightCard = false
        appName = nil
        bundleID = nil
        pid = nil

        releaseKeyWindowToPrimaryHost()
        if let window = overlayWindow {
            window.isOverlayExpanded = false
            window.interactiveFrameInWindow = .zero
            window.isHidden = true
            window.rootViewController = nil
            overlayWindow = nil
            hostingController = nil
        }
    }

    func setExpanded(_ expanded: Bool) {
        if expanded && !isPresented {
            isPresented = true
            ensureWindowAttached()
        }

        let wasExpanded = isExpanded
        isExpanded = expanded
        if !expanded {
            isFullHeightCard = false
        }

        overlayWindow?.isOverlayExpanded = expanded

        if wasExpanded && !expanded {
            releaseKeyWindowToPrimaryHost()
        }

        applyWindowVisibility()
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
        applyWindowVisibility()
    }

    func updateInteractiveFrame(_ frame: CGRect) {
        overlayWindow?.interactiveFrameInWindow = frame
    }

    /// Promotes the overlay window to key window only while the user interacts
    /// with the expanded composer or a presented inspector/settings sheet.
    func acquireKeyWindowForInput() {
        guard isPresented, !isTemporarilyHiddenForStudio, isExpanded, let window = overlayWindow else {
            return
        }
        if window.isHidden {
            window.isHidden = false
        }
        if !window.isKeyWindow {
            window.makeKey()
        }
    }

    /// Dismisses any keyboard active in the overlay window and returns key-window
    /// ownership to LiveContainer's primary host window (skipping LCAgentOverlayWindow).
    func releaseKeyWindowToPrimaryHost() {
        if let window = overlayWindow {
            window.endEditing(true)
            if window.isKeyWindow, let primary = primaryHostWindow(in: window.windowScene) {
                primary.makeKey()
            }
        }
    }

    func openFullStudio() {
        setExpanded(false)
        releaseKeyWindowToPrimaryHost()

        let model = DataManager.shared.model
        model.activeStudioSection = .agent
        model.isStudioPresented = true
    }

    // MARK: - Window Plumbing

    private func ensureWindowAttached() {
        guard let scene = activeWindowScene() else { return }

        if let existing = overlayWindow {
            if existing.windowScene !== scene {
                existing.windowScene = scene
            }
            return
        }

        let window = LCAgentOverlayWindow(windowScene: scene)
        window.isOverlayExpanded = isExpanded
        window.onRequestKeyWindowForInput = { [weak self] in
            self?.acquireKeyWindowForInput()
        }

        let rootView = AnyView(
            LCAgentFloatingOverlayView()
                .environmentObject(DataManager.shared.model)
        )
        let host = UIHostingController(rootView: rootView)
        host.view.backgroundColor = .clear
        host.view.isOpaque = false
        host.safeAreaRegions = .all

        window.rootViewController = host
        self.hostingController = host
        self.overlayWindow = window
    }

    private func applyWindowVisibility() {
        guard let window = overlayWindow else { return }
        let shouldShow = isPresented && !isTemporarilyHiddenForStudio && !DataManager.shared.model.isStudioPresented
        if shouldShow {
            // Never call makeKeyAndVisible() in collapsed state so the guest app
            // keeps uninterrupted keyboard focus.
            if window.isHidden {
                window.isHidden = false
            }
        } else {
            window.endEditing(true)
            if !window.isHidden {
                window.isHidden = true
            }
        }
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
