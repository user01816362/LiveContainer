//
//  LCLinuxBrowserModels.swift
//  LiveContainerSwiftUI
//
//  Data models, error types, and guaranteed one-shot JS dialog completion
//  bridging for the Linux Workspace Browser.
//

import Foundation

// MARK: - Console & Network DevTools Models

enum LCBrowserConsoleLevel: String, CaseIterable, Codable, Hashable, Sendable {
    case log
    case info
    case warn
    case error
    case debug
}

struct LCBrowserConsoleEntry: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let level: LCBrowserConsoleLevel
    let message: String
    let source: String
    let timestamp: Date

    init(
        id: UUID = UUID(),
        level: LCBrowserConsoleLevel,
        message: String,
        source: String = "",
        timestamp: Date = Date()
    ) {
        self.id = id
        self.level = level
        self.message = message
        self.source = source
        self.timestamp = timestamp
    }
}

enum LCBrowserNetworkKind: String, CaseIterable, Codable, Hashable, Sendable {
    case fetch
    case xhr
}

struct LCBrowserNetworkEntry: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let method: String
    let url: String
    let status: Int
    let durationMs: Int
    let kind: LCBrowserNetworkKind
    let error: String?
    let timestamp: Date

    init(
        id: UUID = UUID(),
        method: String,
        url: String,
        status: Int,
        durationMs: Int,
        kind: LCBrowserNetworkKind,
        error: String? = nil,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.method = method
        self.url = url
        self.status = status
        self.durationMs = durationMs
        self.kind = kind
        self.error = error
        self.timestamp = timestamp
    }
}

struct LCBrowserREPLEntry: Identifiable, Hashable, Sendable {
    let id: UUID
    let expression: String
    let output: String
    let isError: Bool
    let timestamp: Date

    init(
        id: UUID = UUID(),
        expression: String,
        output: String,
        isError: Bool,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.expression = expression
        self.output = output
        self.isError = isError
        self.timestamp = timestamp
    }
}

struct LCBrowserBookmark: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var title: String
    var url: String

    init(id: UUID = UUID(), title: String, url: String) {
        self.id = id
        self.title = title
        self.url = url
    }
}

enum LCBrowserUserAgentMode: String, CaseIterable, Codable, Sendable {
    case mobile
    case desktop

    var displayName: String {
        switch self {
        case .mobile:
            return "Mobile"
        case .desktop:
            return "Desktop"
        }
    }

    var systemImage: String {
        switch self {
        case .mobile:
            return "iphone"
        case .desktop:
            return "desktopcomputer"
        }
    }

    var customUserAgent: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let safariStr = "\(v.majorVersion).\(v.minorVersion)"
        switch self {
        case .mobile:
            let osStr = "\(v.majorVersion)_\(v.minorVersion)\(v.patchVersion > 0 ? "_\(v.patchVersion)" : "")"
            return "Mozilla/5.0 (iPhone; CPU iPhone OS \(osStr) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(safariStr) Mobile/15E148 Safari/604.1"
        case .desktop:
            return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(safariStr) Safari/605.1.15"
        }
    }
}

// MARK: - Guaranteed One-Shot JS Dialog Completion Box

/// Thread-safe one-shot wrapper around WebKit's `WKUIDelegate` JS panel completion
/// handlers. Guarantees the handler is called at most once and ALWAYS invoked with
/// a safe fallback on `MainActor` even if the owning dialog or tab is deallocated
/// before user resolution, preventing `NSInternalInconsistencyException` crashes.
private final class LCBrowserJSDialogCompletionBox: @unchecked Sendable {
    enum Outcome: Sendable {
        case alert
        case confirm(Bool)
        case prompt(String?)
    }

    private let lock = NSLock()
    private var handler: (@MainActor @Sendable (Outcome) -> Void)?
    private let fallback: Outcome

    init(
        fallback: Outcome,
        handler: @escaping @MainActor @Sendable (Outcome) -> Void
    ) {
        self.fallback = fallback
        self.handler = handler
    }

    var isResolved: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handler == nil
    }

    @MainActor
    func resolve(_ outcome: Outcome) {
        let taken = takeHandler()
        taken?(outcome)
    }

    private func takeHandler() -> (@MainActor @Sendable (Outcome) -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        let taken = handler
        handler = nil
        return taken
    }

    deinit {
        guard let taken = takeHandler() else { return }
        let fallbackOutcome = fallback
        Task { @MainActor in
            taken(fallbackOutcome)
        }
    }
}

// MARK: - Pending JS Dialog State

@MainActor
final class LCBrowserPendingJSDialog: Identifiable {
    enum Kind {
        case alert
        case confirm
        case prompt(defaultText: String?)
    }

    let id = UUID()
    let kind: Kind
    let message: String
    let origin: String

    private let completionBox: LCBrowserJSDialogCompletionBox

    var isResolved: Bool {
        completionBox.isResolved
    }

    init(
        message: String,
        origin: String,
        onAlertDismiss: @escaping @MainActor @Sendable () -> Void
    ) {
        self.kind = .alert
        self.message = message
        self.origin = origin
        self.completionBox = LCBrowserJSDialogCompletionBox(fallback: .alert) { _ in
            onAlertDismiss()
        }
    }

    init(
        message: String,
        origin: String,
        onConfirm: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        self.kind = .confirm
        self.message = message
        self.origin = origin
        self.completionBox = LCBrowserJSDialogCompletionBox(fallback: .confirm(false)) { outcome in
            if case .confirm(let accepted) = outcome {
                onConfirm(accepted)
            } else {
                onConfirm(false)
            }
        }
    }

    init(
        message: String,
        defaultText: String?,
        origin: String,
        onPrompt: @escaping @MainActor @Sendable (String?) -> Void
    ) {
        self.kind = .prompt(defaultText: defaultText)
        self.message = message
        self.origin = origin
        self.completionBox = LCBrowserJSDialogCompletionBox(fallback: .prompt(nil)) { outcome in
            if case .prompt(let text) = outcome {
                onPrompt(text)
            } else {
                onPrompt(nil)
            }
        }
    }

    func resolveAlert() {
        completionBox.resolve(.alert)
    }

    func resolveConfirm(_ accepted: Bool) {
        completionBox.resolve(.confirm(accepted))
    }

    func resolvePrompt(_ text: String?) {
        completionBox.resolve(.prompt(text))
    }

    func cancelIfNeeded() {
        switch kind {
        case .alert:
            completionBox.resolve(.alert)
        case .confirm:
            completionBox.resolve(.confirm(false))
        case .prompt:
            completionBox.resolve(.prompt(nil))
        }
    }
}

// MARK: - Browser Error

enum LCLinuxBrowserError: LocalizedError, Sendable {
    case noActiveTab
    case invalidURL(String)
    case javaScriptFailed(String)
    case snapshotFailed(String)

    var errorDescription: String? {
        switch self {
        case .noActiveTab:
            return "No browser tab is available."
        case .invalidURL(let raw):
            return "Could not resolve '\(raw)' into a valid URL."
        case .javaScriptFailed(let reason):
            return "JavaScript evaluation failed: \(reason)"
        case .snapshotFailed(let reason):
            return "Browser snapshot failed: \(reason)"
        }
    }
}
