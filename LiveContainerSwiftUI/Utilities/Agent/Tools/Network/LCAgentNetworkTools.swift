//
//  LCAgentNetworkTools.swift
//  LiveContainerSwiftUI
//
//  Agent tool for reading the host iOS network and Linux container NAT state.
//  Disabled by default; requires `allowLocalNetworkInspection` in agent settings.
//

import Foundation

enum LCAgentNetworkTools {
    static let toolDefinitions: [LCAgentToolDefinition] = [
        LCAgentToolDefinition(
            name: "network_inspect",
            description: "Inspect LiveContainer's host iOS network interfaces, NWPathMonitor path state, and (when running) the Linux container's forwarded ports. Privacy-gated: disabled unless 'Allow Local Network Inspection' is enabled in Agent Settings (off by default).",
            inputSchema: LCAgentToolHelpers.schema(
                properties: [
                    "include_linux": LCAgentToolHelpers.prop("boolean", "Include the active Linux container network status when a container is running (default true).")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "lan_devices",
            description: "Discover devices and services on the local Wi-Fi network via Bonjour/mDNS (HomeKit, Google Cast, AirPlay, Sonos, Roku, printers, ADB / Android TV wireless debugging, etc.) with resolved hostnames, IPv4 addresses, ports and TXT metadata. Privacy-gated by the same off-by-default 'Allow Local Network Inspection' setting.",
            inputSchema: LCAgentToolHelpers.schema(
                properties: [
                    "service_types": LCAgentToolHelpers.prop("string", "Optional comma-separated Bonjour service types (e.g. '_homekit._tcp,_googlecast._tcp'); defaults to the types declared in Info.plist NSBonjourServices."),
                    "timeout_seconds": LCAgentToolHelpers.prop("number", "Discovery duration in seconds (0.5-8, default 2)."),
                    "query": LCAgentToolHelpers.prop("string", "Optional case-insensitive filter on name, service, host or IP.")
                ],
                required: []
            )
        )
    ]

    /// Privacy gate shared by all host-side local-network agent tools
    /// (`network_inspect`, `lan_devices`, and LAN targets of `web_fetch`/`download_file`).
    /// Public HTTPS hosts remain accessible regardless of this setting.
    @MainActor
    static func localNetworkAccessError(for tool: String) -> String? {
        guard !LCAgentSessionManager.shared.config.allowLocalNetworkInspection else { return nil }
        return "Local network access is off (privacy default). Enable 'Allow Local Network Inspection' in Agent Settings or via agent_settings(action: 'update', allow_local_network_inspection: true) to let the agent use \(tool) on local/LAN hosts."
    }

    @MainActor
    static func gateLocalURL(_ url: URL, tool: String) -> LCAgentToolExecutionOutcome? {
        guard let host = url.host, LCAgentEndpointValidator.isLocalOrPrivateHost(host),
              let message = localNetworkAccessError(for: tool) else { return nil }
        return LCAgentToolExecutionOutcome(content: message, isError: true)
    }

    @MainActor
    static func execute(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        if let message = localNetworkAccessError(for: "network_inspect") {
            return LCAgentToolExecutionOutcome(content: message, isError: true)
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
