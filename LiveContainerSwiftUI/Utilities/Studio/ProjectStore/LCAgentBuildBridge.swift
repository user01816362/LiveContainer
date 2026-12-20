//
//  LCAgentBuildBridge.swift
//  LiveContainerSwiftUI
//
//  Pluggable on-device Studio compiler and IPA export bridge protocol.
//

import Foundation

// MARK: - Pluggable Compiler / Export Bridge (Milestone 4 Hook)

protocol LCAgentBuildBridge: Sendable {
    func buildProject(projectId: String, configuration: String) async throws -> String
    func exportIPA(projectId: String) async throws -> String
}
