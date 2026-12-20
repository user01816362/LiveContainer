//
//  LCAgentNavigationModels.swift
//  LiveContainerSwiftUI
//
//  Navigation tab enums and local voice/text command models for LiveContainer's Studio & Agent.
//

import Foundation

// MARK: - Studio & Builder Navigation

enum LCBuilderTab: String, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case projects, editor, console, sdks, settings
    var id: String { rawValue }
}

enum LCLinuxTab: String, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case terminal, browser, files, systems, settings
    var id: String { rawValue }
}

enum LCStudioSection: String, CaseIterable, Identifiable, Codable, Sendable {
    case agent
    case dumps

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .agent:
            return "Agent"
        case .dumps:
            return "Dumps"
        }
    }

    var systemImage: String {
        switch self {
        case .agent:
            return "sparkles"
        case .dumps:
            return "cpu"
        }
    }
}

// MARK: - Local Voice / Text Commands

enum LCAgentLocalCommand: Equatable, Sendable {
    case stop

    private static let fillerWords: Set<String> = ["please", "ok", "okay", "now", "just", "um", "uh"]

    init?(utterance: String) {
        let normalized = Self.normalize(utterance)
        switch normalized {
        case "stop", "stop it", "cancel", "cancel it", "cancel that", "never mind", "nevermind":
            self = .stop
        default:
            return nil
        }
    }

    static func normalize(_ utterance: String) -> String {
        var words: [String] = []
        let cleaned = utterance.lowercased()
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        for raw in cleaned {
            let word = String(raw)
            if !fillerWords.contains(word) && word != words.last {
                words.append(word)
            }
        }
        return words.joined(separator: " ")
    }
}
