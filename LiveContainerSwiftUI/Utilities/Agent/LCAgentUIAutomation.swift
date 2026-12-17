//
//  LCAgentUIAutomation.swift
//  LiveContainerSwiftUI
//
//  Deterministic UI automation primitives for LiveContainer's Debug Studio agent tools:
//  model coordinate mapping, screen observation caching, multi-step trust decay,
//  risk gating for committing/deleting/messaging actions, compact element formatting,
//  and tree-fingerprint settling.
//

import Foundation

// MARK: - Model Coordinates

enum LCAgentModelCoordinates: Sendable, Equatable {
    case points
    case normalized1000

    static func preferred(provider: LCAgentProviderKind, modelId: String) -> Self {
        (provider == .gemini || modelId.lowercased().contains("gemini")) ? .normalized1000 : .points
    }

    func fromScreen(x: Double, y: Double, width: Double, height: Double) -> (Double, Double) {
        guard self == .normalized1000, width.isFinite, height.isFinite, width > 0, height > 0 else {
            return (x, y)
        }
        return ((x / width) * 1000.0, (y / height) * 1000.0)
    }

    func toScreen(x: Double, y: Double, width: Double, height: Double) -> (Double, Double) {
        guard self == .normalized1000, width.isFinite, height.isFinite, width > 0, height > 0 else {
            return (x, y)
        }
        return ((x / 1000.0) * width, (y / 1000.0) * height)
    }
}

// MARK: - Screen Observation & Session Cache

struct LCAgentScreenObservation: Sendable, Equatable {
    let elements: [LCDebugAccessibilityElement]
    let pointWidth: Double
    let pointHeight: Double
    let keyboardVisible: Bool
    let capturedAt: Date

    private static let textInputRoles: Set<String> = [
        "textfield", "securetextfield", "textview", "searchfield", "textarea", "textbox", "combobox"
    ]
    private static let keyRoles: Set<String> = ["key", "keyboardkey"]
    private static let toggleRoles: Set<String> = ["switch", "toggle", "checkbox", "radiobutton"]

    init(
        elements: [LCDebugAccessibilityElement],
        pointWidth: Double,
        pointHeight: Double,
        keyboardVisible: Bool = false,
        capturedAt: Date = Date()
    ) {
        self.elements = elements
        self.pointWidth = pointWidth
        self.pointHeight = pointHeight
        self.keyboardVisible = keyboardVisible
        self.capturedAt = capturedAt
    }

    func element(atIndex index: Int) -> LCDebugAccessibilityElement? {
        if index >= 0, index < elements.count, elements[index].index == index { return elements[index] }
        return elements.first(where: { $0.index == index })
    }

    func element(matchingLabel query: String) -> LCDebugAccessibilityElement? {
        guard !query.isEmpty else { return nil }
        var exactNonInteractive: LCDebugAccessibilityElement?
        var subInteractive: LCDebugAccessibilityElement?
        var subNonInteractive: LCDebugAccessibilityElement?

        for el in elements {
            let ident = el.identifier ?? ""
            let exact = el.label.caseInsensitiveCompare(query) == .orderedSame
                || (!ident.isEmpty && ident.caseInsensitiveCompare(query) == .orderedSame)
            if exact {
                if el.interactive { return el }
                if exactNonInteractive == nil { exactNonInteractive = el }
                continue
            }
            let sub = (!el.label.isEmpty && el.label.localizedCaseInsensitiveContains(query))
                || (!ident.isEmpty && ident.localizedCaseInsensitiveContains(query))
            if sub {
                if el.interactive, subInteractive == nil { subInteractive = el }
                else if !el.interactive, subNonInteractive == nil { subNonInteractive = el }
            }
        }
        return exactNonInteractive ?? subInteractive ?? subNonInteractive
    }

    func elements(containingX x: Double, y: Double) -> [LCDebugAccessibilityElement] {
        guard x.isFinite, y.isFinite else { return [] }
        return elements.compactMap { el -> (LCDebugAccessibilityElement, Double)? in
            guard el.frame.count >= 4 else { return nil }
            let (fx, fy, fw, fh) = (el.frame[0], el.frame[1], el.frame[2], el.frame[3])
            guard fx.isFinite, fy.isFinite, fw.isFinite, fh.isFinite, fw > 0, fh > 0 else { return nil }
            guard x >= fx, x <= fx + fw, y >= fy, y <= fy + fh else { return nil }
            return (el, fw * fh)
        }
        .sorted { $0.1 < $1.1 }
        .map(\.0)
    }

    func element(atX x: Double, y: Double) -> LCDebugAccessibilityElement? {
        elements(containingX: x, y: y).first
    }

    func center(of element: LCDebugAccessibilityElement) -> (Double, Double)? {
        guard element.frame.count >= 4 else { return nil }
        let (fx, fy, fw, fh) = (element.frame[0], element.frame[1], element.frame[2], element.frame[3])
        guard fx.isFinite, fy.isFinite, fw.isFinite, fh.isFinite, fw >= 0, fh >= 0 else { return nil }
        return (fx + fw * 0.5, fy + fh * 0.5)
    }

    func resolve(step: LCDebugDriveStep) -> LCDebugAccessibilityElement? {
        switch step.action {
        case "tap":
            if let index = step.index { return element(atIndex: index) }
            return step.label.flatMap { element(matchingLabel: $0) }
        case "tap_xy":
            guard let x = step.x, let y = step.y else { return nil }
            return element(atX: x, y: y)
        default:
            return nil
        }
    }

    static func isTextInput(_ element: LCDebugAccessibilityElement) -> Bool {
        textInputRoles.contains(normalizedRole(element))
    }

    static func isKey(_ element: LCDebugAccessibilityElement) -> Bool {
        keyRoles.contains(normalizedRole(element))
    }

    static func isToggle(_ element: LCDebugAccessibilityElement) -> Bool {
        toggleRoles.contains(normalizedRole(element))
    }

    func isTextInput(_ element: LCDebugAccessibilityElement) -> Bool { Self.isTextInput(element) }
    func isKey(_ element: LCDebugAccessibilityElement) -> Bool { Self.isKey(element) }
    func isToggle(_ element: LCDebugAccessibilityElement) -> Bool { Self.isToggle(element) }

    var fingerprint: [String] { Self.fingerprint(of: elements) }

    static func fingerprint(of elements: [LCDebugAccessibilityElement]) -> [String] {
        elements.map { el in
            let roundedFrame = el.frame.count >= 4
                ? String(format: "%.0f,%.0f,%.0f,%.0f", el.frame[0], el.frame[1], el.frame[2], el.frame[3])
                : ""
            return "\(el.role)|\(el.label)|\(el.value ?? "")|\(el.enabled)|\(el.interactive)|\(roundedFrame)"
        }
    }

    private static func normalizedRole(_ element: LCDebugAccessibilityElement) -> String {
        element.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

@MainActor
enum LCAgentLastObservationCache {
    private static var sessionID: ObjectIdentifier?
    private static var observation: LCAgentScreenObservation?

    static func record(_ observation: LCAgentScreenObservation, for manager: LCDebugStudioManager) {
        self.sessionID = ObjectIdentifier(manager)
        self.observation = observation
    }

    static func get(for manager: LCDebugStudioManager) -> LCAgentScreenObservation? {
        sessionID == ObjectIdentifier(manager) ? observation : nil
    }

    static func clear() {
        sessionID = nil
        observation = nil
    }
}

// MARK: - Screen Trust

enum LCAgentScreenTrust: Sendable, Equatable {
    case asObserved
    case focusOnly
    case unknown

    func permits(_ step: LCDebugDriveStep) -> Bool {
        switch self {
        case .asObserved: return true
        case .focusOnly: return step.action == "type" || step.action == "enter" || step.action == "wait"
        case .unknown: return step.action == "wait"
        }
    }

    func after(_ step: LCDebugDriveStep, in observation: LCAgentScreenObservation?) -> LCAgentScreenTrust {
        switch step.action {
        case "wait": return self
        case "type": return .focusOnly
        case "tap", "tap_xy":
            guard let observation, let target = observation.resolve(step: step) else { return .unknown }
            if observation.isKey(target) { return self }
            if observation.isTextInput(target) { return .focusOnly }
            return .unknown
        default: return .unknown
        }
    }
}

// MARK: - Risk Gate

enum LCAgentUIRiskGate {
    private static let committingWords: Set<String> = [
        "send", "resend", "post", "repost", "reply", "tweet", "retweet",
        "publish", "submit", "pay", "buy", "purchase", "subscribe",
        "donate", "checkout", "transfer", "confirm"
    ]
    private static let committingPhrases: [[String]] = [
        ["place", "order"], ["order", "now"], ["complete", "order"]
    ]
    private static let deletingWords: Set<String> = [
        "delete", "remove", "erase", "trash", "uninstall", "wipe"
    ]
    private static let messagingWords: Set<String> = [
        "message", "imessage", "reply", "comment", "chat", "send", "post", "tweet"
    ]
    private static let controlRoles: Set<String> = [
        "button", "link", "cell", "menuitem", "tab", "key", "keyboardkey"
    ]
    private static let maxControlLabelWords = 6

    static func riskReason(for step: LCDebugDriveStep, in observation: LCAgentScreenObservation?) -> String? {
        switch step.action {
        case "tap", "tap_xy": return tapRiskReason(for: step, in: observation)
        case "enter": return enterRiskReason(in: observation)
        default: return nil
        }
    }

    static func words(in text: String) -> [String] {
        let scalars = Array(text.unicodeScalars)
        guard !scalars.isEmpty else { return [] }
        let (letters, digits, lower, upper) = (
            CharacterSet.letters, CharacterSet.decimalDigits,
            CharacterSet.lowercaseLetters, CharacterSet.uppercaseLetters
        )
        var result: [String] = []
        var current: [UnicodeScalar] = []
        func flush() {
            guard !current.isEmpty else { return }
            result.append(String(String.UnicodeScalarView(current)).lowercased())
            current.removeAll(keepingCapacity: true)
        }
        for i in scalars.indices {
            let s = scalars[i]
            let isAlpha = letters.contains(s), isDigit = digits.contains(s)
            guard isAlpha || isDigit else { flush(); continue }
            if let prev = current.last {
                let nextLower = (i + 1 < scalars.count) && lower.contains(scalars[i + 1])
                if (letters.contains(prev) && isDigit) || (digits.contains(prev) && isAlpha)
                    || (lower.contains(prev) && upper.contains(s))
                    || (upper.contains(prev) && upper.contains(s) && nextLower) {
                    flush()
                }
            }
            current.append(s)
        }
        flush()
        return result
    }

    private static func tapRiskReason(for step: LCDebugDriveStep, in observation: LCAgentScreenObservation?) -> String? {
        guard let observation else {
            if step.action == "tap", let label = step.label,
               let match = matchActionRisk(in: label, maxWords: maxControlLabelWords, includeDeleting: true) {
                return "tapping \"\(label)\" matches \(match)"
            }
            return nil
        }
        var candidates: [LCDebugAccessibilityElement] = []
        if step.action == "tap" {
            if let target = observation.resolve(step: step) {
                if isIgnoredForTap(target) { return nil }
                if let c = observation.center(of: target) {
                    candidates = observation.elements(containingX: c.0, y: c.1)
                }
                if !candidates.contains(where: { $0.index == target.index }) {
                    candidates.insert(target, at: 0)
                }
            } else if step.index == nil, let label = step.label,
                      let match = matchActionRisk(in: label, maxWords: maxControlLabelWords, includeDeleting: true) {
                return "tapping \"\(label)\" matches \(match)"
            }
        } else {
            guard let x = step.x, let y = step.y, x.isFinite, y.isFinite else { return nil }
            candidates = observation.elements(containingX: x, y: y)
            if let target = candidates.first, isIgnoredForTap(target) { return nil }
        }
        for el in candidates where !isIgnoredForTap(el) {
            if let match = matchElementRisk(el, includeDeleting: true) {
                return "tapping \(describe(el)) matches \(match)"
            }
        }
        return nil
    }

    private static func enterRiskReason(in observation: LCAgentScreenObservation?) -> String? {
        guard let observation else { return nil }
        for el in observation.elements {
            if observation.isTextInput(el) {
                let match = findKeyword(in: words(in: el.label), keywords: messagingWords)
                    ?? el.identifier.flatMap { findKeyword(in: words(in: $0), keywords: messagingWords) }
                if let match {
                    return "pressing enter while \(describe(el)) matches messaging keyword '\(match)'"
                }
            } else if !observation.isToggle(el), isActionableControl(el),
                      let match = matchElementRisk(el, includeDeleting: false) {
                return "pressing enter with visible \(describe(el)) matching \(match)"
            }
        }
        return nil
    }

    private static func isIgnoredForTap(_ el: LCDebugAccessibilityElement) -> Bool {
        LCAgentScreenObservation.isKey(el) || LCAgentScreenObservation.isTextInput(el) || LCAgentScreenObservation.isToggle(el)
    }

    private static func isActionableControl(_ el: LCDebugAccessibilityElement) -> Bool {
        el.interactive || controlRoles.contains(el.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    private static func matchElementRisk(_ el: LCDebugAccessibilityElement, includeDeleting: Bool) -> String? {
        if let m = matchActionRisk(in: el.label, maxWords: maxControlLabelWords, includeDeleting: includeDeleting) { return m }
        if let id = el.identifier, !id.isEmpty {
            return matchActionRisk(in: id, maxWords: nil, includeDeleting: includeDeleting)
        }
        return nil
    }

    private static func matchActionRisk(in text: String, maxWords: Int?, includeDeleting: Bool) -> String? {
        let tokens = words(in: text)
        guard !tokens.isEmpty, maxWords.map({ tokens.count <= $0 }) ?? true else { return nil }
        if let m = findKeyword(in: tokens, keywords: committingWords, phrases: committingPhrases) {
            return "committing keyword '\(m)'"
        }
        if includeDeleting, let m = findKeyword(in: tokens, keywords: deletingWords) {
            return "deleting keyword '\(m)'"
        }
        return nil
    }

    private static func findKeyword(in tokens: [String], keywords: Set<String>, phrases: [[String]] = []) -> String? {
        if let hit = tokens.first(where: { keywords.contains($0) }) { return hit }
        for phrase in phrases where !phrase.isEmpty && tokens.count >= phrase.count {
            for start in 0...(tokens.count - phrase.count)
                where tokens[start..<(start + phrase.count)].elementsEqual(phrase) {
                return phrase.joined(separator: " ")
            }
        }
        return nil
    }

    private static func describe(_ el: LCDebugAccessibilityElement) -> String {
        let name = !el.label.isEmpty ? el.label : (el.identifier ?? "")
        return name.isEmpty ? "\(el.role) [\(el.index)]" : "\(el.role) [\(el.index)] \"\(name)\""
    }
}

// MARK: - Element Formatter

enum LCAgentElementFormatter {
    static func formatElements(
        _ elements: [LCDebugAccessibilityElement],
        pointWidth: Double,
        pointHeight: Double,
        coordinates: LCAgentModelCoordinates,
        limit: Int
    ) -> [String] {
        guard limit > 0 else { return [] }
        return elements.prefix(limit).map { el in
            var parts: [String] = ["[\(el.index)]", el.role]
            let label = singleLine(el.label)
            if !label.isEmpty { parts.append("\"\(label)\"") }
            if let raw = el.value, !raw.isEmpty {
                let val: String
                if LCAgentScreenObservation.isToggle(el), raw == "1" { val = "on" }
                else if LCAgentScreenObservation.isToggle(el), raw == "0" { val = "off" }
                else { val = singleLine(raw) }
                parts.append("(\(val))")
            }
            if let id = el.identifier, !id.isEmpty { parts.append("id=\"\(singleLine(id))\"") }
            if el.frame.count >= 4,
               el.frame[0].isFinite, el.frame[1].isFinite, el.frame[2].isFinite, el.frame[3].isFinite {
                let (mx, my) = coordinates.fromScreen(
                    x: el.frame[0] + el.frame[2] * 0.5,
                    y: el.frame[1] + el.frame[3] * 0.5,
                    width: pointWidth,
                    height: pointHeight
                )
                parts.append(String(format: "at %.0f,%.0f", mx, my))
            }
            var flags: [String] = []
            if el.interactive { flags.append("interactive") }
            if !el.enabled { flags.append("disabled") }
            if !flags.isEmpty { parts.append("[\(flags.joined(separator: ","))]") }
            return parts.joined(separator: " ")
        }
    }

    private static func singleLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }
}

// MARK: - Screen Settling

enum LCAgentScreenSettling {
    @MainActor
    static func waitUntilSettled(
        manager: LCDebugStudioManager,
        timeout: TimeInterval = 1.5,
        pollInterval: TimeInterval = 0.15
    ) async -> LCDebugScreenshotResult? {
        let clampedPoll = max(0.05, pollInterval)
        let deadline = Date().addingTimeInterval(max(0, timeout))
        var previousFingerprint: [String]?
        var latest: LCDebugScreenshotResult?

        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(clampedPoll)) } catch { break }
            if Task.isCancelled { break }
            guard let snapshot = try? await manager.captureScreenshot(
                includeTree: true,
                maxWidth: 0,
                includeImage: false
            ), snapshot.ok else {
                break
            }
            if snapshot.elements != nil || latest == nil { latest = snapshot }
            if let elements = snapshot.elements {
                let fp = LCAgentScreenObservation.fingerprint(of: elements)
                if previousFingerprint == fp { return snapshot }
                previousFingerprint = fp
            }
            if Date().addingTimeInterval(clampedPoll) > deadline { break }
        }
        return latest
    }
}
