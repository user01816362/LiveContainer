//
//  LCAgentMode.swift
//  LiveContainerSwiftUI
//
//  Primary agent operating modes, mirroring the Plan / Build split from modern
//  coding agents with an explicit Auto posture. Enforced at the tool-registry
//  level rather than by prompt alone.
//

import Foundation

enum LCAgentMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case build
    case plan
    case auto

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .build: "Build"
        case .plan: "Plan"
        case .auto: "Auto"
        }
    }

    var iconName: String {
        switch self {
        case .build: "hammer"
        case .plan: "map"
        case .auto: "bolt"
        }
    }

    var subtitle: String {
        switch self {
        case .build: "Full tools; confirm destructive actions."
        case .plan: "Read-only exploration and planning; mutating tools disabled."
        case .auto: "Run tools autonomously; still honor explicit confirm gates."
        }
    }

    var systemDirective: String {
        switch self {
        case .build:
            "Mode: Build. You may read and modify the workspace and run tools. Ask for confirmation before destructive or irreversible actions."
        case .plan:
            "Mode: Plan (read-only). Mutating tools are disabled for this mode. Explore the workspace, research, and produce a concrete step-by-step plan with files, risks, and verification steps. Do not claim to have made changes."
        case .auto:
            "Mode: Auto. Execute allowed tools autonomously without requesting routine confirmation, but still honor every tool's explicit confirm requirement and call ask_user for irreversible or account-level actions."
        }
    }

    var allowsMutatingTools: Bool { self != .plan }
}
