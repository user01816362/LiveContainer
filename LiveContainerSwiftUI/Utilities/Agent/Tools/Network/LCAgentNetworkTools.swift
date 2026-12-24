//
//  LCAgentNetworkTools.swift
//  LiveContainerSwiftUI
//
//  Agent tool for reading the host iOS network and Linux container NAT state.
//  Disabled by default; requires `allowLocalNetworkInspection` in agent settings.
//

import Foundation

enum LCAgentNetworkTools {
    static let toolDefinition = LCAgentToolDefinition(
        name: "network_inspect",
        description: "Inspect LiveContainer's host iOS network interfaces, NWPathMonitor path state, and (when running) the Linux container's forwarded ports. Privacy-gated: disabled unless 'Allow Local Network Inspection' is enabled in Agent Settings (off by default).",
        inputSchema: schema(
            properties: [
                "include_linux": prop("boolean", "Include the active Linux container network status when a container is running (default true).")
            ],
            required: []
        )
    )

    @MainActor
    static func execute(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let config = LCAgentSessionManager.shared.config
        guard config.allowLocalNetworkInspection else {
            return LCAgentToolExecutionOutcome(
                content: "Local network inspection is off (privacy default). Enable 'Allow Local Network Inspection' in Agent Settings or via agent_settings(action: 'update', allow_local_network_inspection: true) to use network_inspect.",
                isError: true
            )
        }

        var report = LCAgentNetworkDiagnostics.snapshot()
        let includeLinux = args["include_linux"]?.boolValue ?? true
        if includeLinux {
            let manager = LCLinuxWorkspaceManager.shared
            if manager.isRunning, let status = manager.networkStatus {
                report.linuxNetwork = LCAgentLinuxTools.formatNetworkStatus(status)
            }
        }
        return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: LCAgentNetworkDiagnostics.format(report)))
    }

}
