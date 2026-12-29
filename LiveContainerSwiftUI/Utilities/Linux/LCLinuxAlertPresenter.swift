//  LCLinuxAlertPresenter.swift
//  LiveContainerSwiftUI
//
//  Queued, copyable Linux error alerts. One alert at a time, deduplicated by
//  title+message, presented only while the app is active with no other modal.

import Foundation
import UIKit

@MainActor
final class LCLinuxAlertPresenter {
    static let shared = LCLinuxAlertPresenter()

    struct Action {
        let title: String
        let role: UIAlertAction.Style
        let handler: () -> Void
    }

    private struct PendingAlert {
        let title: String
        let message: String
        let actions: [Action]
    }

    private var queue: [PendingAlert] = []
    private var isPresenting = false
    private var lastPresented: (title: String, message: String)?
    private init() {}

    func report(_ error: any Error, title: String = "Linux", context: String? = nil, actions: [Action] = []) {
        let message = LCLinuxDiagnosticMessage.describe(error, context: context)
        enqueue(PendingAlert(title: title, message: message, actions: actions))
    }

    func report(title: String, message: String, actions: [Action] = []) {
        enqueue(PendingAlert(title: title, message: message, actions: actions))
    }

    private func enqueue(_ alert: PendingAlert) {
        guard !(lastPresented?.title == alert.title && lastPresented?.message == alert.message),
              !queue.contains(where: { $0.title == alert.title && $0.message == alert.message }) else {
            return
        }
        queue.append(alert)
        drain()
    }

    private func drain() {
        guard !isPresenting, !queue.isEmpty,
              UIApplication.shared.applicationState == .active,
              let presenter = topViewController(), presenter.presentedViewController == nil else {
            return
        }
        let alert = queue.removeFirst()
        lastPresented = (alert.title, alert.message)
        isPresenting = true

        let controller = UIAlertController(title: alert.title, message: alert.message, preferredStyle: .alert)
        controller.addAction(UIAlertAction(title: "Copy", style: .default) { _ in
            UIPasteboard.general.string = "\(alert.title)\n\(alert.message)"
        })
        // SwiftUI's .destructive would add Cancel to a UIAlertController action.
        for action in alert.actions {
            controller.addAction(UIAlertAction(title: action.title, style: action.role == .destructive ? .default : action.role) { _ in
                action.handler()
            })
        }
        controller.addAction(UIAlertAction(title: "OK", style: .cancel) { [weak self] _ in
            self?.isPresenting = false
            self?.drain()
        })
        presenter.present(controller, animated: true)
    }

    private func topViewController(from base: UIViewController? = nil) -> UIViewController? {
        let root = base ?? UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.rootViewController
        guard let root else { return nil }
        var current = root
        while let next = current.presentedViewController {
            current = next
        }
        return current
    }
}
