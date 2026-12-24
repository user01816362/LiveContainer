//
//  LCAgentNetworkDiagnostics.swift
//  LiveContainerSwiftUI
//
//  Host-level iOS network inspection for the AI agent, gated behind the
//  `allowLocalNetworkInspection` privacy setting (off by default).
//
//  Uses Apple's Network framework (NWPathMonitor) for path/interface state and
//  Darwin `getifaddrs` for host IPv4/IPv6 addresses. Linux container NAT details
//  are included when a Linux OS is running.
//

import Foundation
import Network
import Darwin

struct LCAgentHostNetworkReport: Sendable {
    struct Interface: Sendable {
        let name: String
        let family: String
        let address: String
        let netmask: String?
        let isUp: Bool
        let isLoopback: Bool
        let role: String
    }

    let pathStatus: String
    let interfacesAvailable: [String]
    let isExpensive: Bool
    let isConstrained: Bool
    let supportsDNS: Bool
    let supportsIPv4: Bool
    let supportsIPv6: Bool
    let hostInterfaces: [Interface]
    var linuxNetwork: String?
}

enum LCAgentNetworkDiagnostics {
    static func snapshot() -> LCAgentHostNetworkReport {
        let monitor = NWPathMonitor()
        let path = monitor.currentPath
        monitor.cancel()

        let available = path.availableInterfaces.map { iface in
            "\(iface.name) (\(String(describing: iface.type)), index \(iface.index))"
        }
        let interfaces = readHostInterfaces()

        return LCAgentHostNetworkReport(
            pathStatus: Self.pathStatusText(path.status),
            interfacesAvailable: available,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained,
            supportsDNS: path.supportsDNS,
            supportsIPv4: path.supportsIPv4,
            supportsIPv6: path.supportsIPv6,
            hostInterfaces: interfaces,
            linuxNetwork: nil
        )
    }

    static func format(_ report: LCAgentHostNetworkReport) -> String {
        var lines: [String] = [
            "Host iOS Network (NWPathMonitor + getifaddrs):",
            "- path_status: \(report.pathStatus)",
            "- available_interfaces: \(report.interfacesAvailable.isEmpty ? "(none)" : report.interfacesAvailable.joined(separator: ", "))",
            "- expensive: \(report.isExpensive) | constrained: \(report.isConstrained) | dns: \(report.supportsDNS) | ipv4: \(report.supportsIPv4) | ipv6: \(report.supportsIPv6)"
        ]
        if report.hostInterfaces.isEmpty {
            lines.append("- host_addresses: (none visible)")
        } else {
            lines.append("- host_addresses:")
            for iface in report.hostInterfaces {
                let state = iface.isUp ? "UP" : "DOWN"
                let mask = iface.netmask.map { " netmask=\($0)" } ?? ""
                lines.append("  * \(iface.name) [\(iface.role)] \(iface.family) \(iface.address) (\(state)\(mask))")
            }
        }
        if let linuxNetwork = report.linuxNetwork {
            lines.append("- linux_container_network: \(linuxNetwork)")
        }
        lines.append("")
        lines.append("Notes:")
        lines.append("- Host Wi-Fi/cellular addresses are read from LiveContainer's own iOS network namespace.")
        lines.append("- The Linux OS uses its own NAT network (100.64.0.0/10) and host port mirroring; its guest IP is not the iOS LAN IP.")
        lines.append("- iOS Local Network permission controls whether other apps (e.g. Safari) can reach LiveContainer's mirrored ports.")
        return lines.joined(separator: "\n")
    }

    private static func pathStatusText(_ status: NWPath.Status) -> String {
        switch status {
        case .satisfied: "satisfied"
        case .unsatisfied: "unsatisfied"
        case .requiresConnection: "requires_connection"
        @unknown default: "unknown"
        }
    }

    private static func readHostInterfaces() -> [LCAgentHostNetworkReport.Interface] {
        var result: [LCAgentHostNetworkReport.Interface] = []
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return result }
        defer { freeifaddrs(first) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard let namePtr = entry.pointee.ifa_name,
                  let addrPtr = entry.pointee.ifa_addr else { continue }
            let name = String(cString: namePtr)
            let family = Int32(addrPtr.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6,
                  let address = string(for: addrPtr, family: family) else { continue }

            var netmask: String?
            if let maskPtr = entry.pointee.ifa_netmask {
                netmask = string(for: maskPtr, family: family)
            }
            result.append(
                LCAgentHostNetworkReport.Interface(
                    name: name,
                    family: family == AF_INET ? "IPv4" : "IPv6",
                    address: address,
                    netmask: netmask,
                    isUp: (flags & IFF_UP) != 0,
                    isLoopback: (flags & IFF_LOOPBACK) != 0,
                    role: role(for: name)
                )
            )
        }
        return result.sorted {
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.family < $1.family
        }
    }

    private static func role(for name: String) -> String {
        if name.hasPrefix("lo") { return "loopback" }
        if name.hasPrefix("en") { return "Wi-Fi / Ethernet" }
        if name.hasPrefix("pdp_ip") { return "cellular" }
        if name.hasPrefix("utun") || name.hasPrefix("ipsec") { return "VPN tunnel" }
        if name.hasPrefix("bridge") { return "Personal Hotspot bridge" }
        if name.hasPrefix("awdl") || name.hasPrefix("llw") { return "local peer link" }
        return "other"
    }

    private static func string(for ptr: UnsafePointer<sockaddr>, family: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if family == AF_INET {
            let sin = ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            var addr = sin.sin_addr
            guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        } else {
            let sin6 = ptr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            var addr = sin6.sin6_addr
            guard inet_ntop(AF_INET6, &addr, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
