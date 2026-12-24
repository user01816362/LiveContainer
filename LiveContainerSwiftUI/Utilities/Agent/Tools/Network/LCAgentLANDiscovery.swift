//
//  LCAgentLANDiscovery.swift
//  LiveContainerSwiftUI
//
//  Bonjour/mDNS device discovery on the local network for the AI agent.
//  Uses Apple's NetServiceBrowser with the service types already declared in
//  Info.plist's NSBonjourServices, and resolves each discovered service to a
//  hostname / IPv4 address / port. Privacy-gated off by default.
//

import Foundation
import Network

struct LCLANDiscoveredDevice: Sendable, Identifiable {
    let id: String
    let name: String
    let serviceType: String
    let hostName: String?
    let ipAddress: String?
    let port: Int?
    let txtRecord: [String: String]

    var summary: String {
        var parts = ["name=\(name)", "service=\(serviceType)"]
        if let hostName { parts.append("host=\(hostName)") }
        if let ipAddress { parts.append("ip=\(ipAddress)") }
        if let port { parts.append("port=\(port)") }
        if !txtRecord.isEmpty {
            let txt = txtRecord.sorted { $0.key < $1.key }
                .prefix(4)
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: ", ")
            parts.append("txt={\(txt)}")
        }
        return "- " + parts.joined(separator: " | ")
    }
}

/// Foundation delivers NetServiceBrowser/NetService delegate callbacks on the main run loop,
/// but NetService itself is not marked Sendable.
private struct LCUncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
}

@MainActor
final class LCLANDiscoverySession: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    /// Service types already listed in Info.plist NSBonjourServices.
    static let defaultServiceTypes: [String] = [
        "_homekit._tcp",
        "_googlecast._tcp",
        "_airplay._tcp",
        "_raop._tcp",
        "_spotify-connect._tcp",
        "_sonos._tcp",
        "_roku-rcp._tcp",
        "_daap._tcp",
        "_printer._tcp",
        "_companion-link._tcp",
        "_adb._tcp",
        "_adb-tls-pairing._tcp",
        "_adb-tls-connect._tcp"
    ]

    private let browser = NetServiceBrowser()
    private let serviceTypes: [String]
    private let timeoutSeconds: Double
    private let completion: ([LCLANDiscoveredDevice]) -> Void
    private var pending = Set<NetService>()
    private var resolved: [String: LCLANDiscoveredDevice] = [:]
    private var finished = false
    private var timer: Timer?

    init(serviceTypes: [String], timeoutSeconds: Double, completion: @escaping ([LCLANDiscoveredDevice]) -> Void) {
        self.serviceTypes = serviceTypes.isEmpty ? Self.defaultServiceTypes : serviceTypes
        self.timeoutSeconds = min(max(0.5, timeoutSeconds), 8.0)
        self.completion = completion
        super.init()
        browser.delegate = self
    }

    func start() {
        for type in serviceTypes {
            browser.searchForServices(ofType: type, inDomain: "local.")
        }
        timer = Timer.scheduledTimer(withTimeInterval: timeoutSeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        timer?.invalidate()
        browser.stop()
        for service in pending { service.stop() }
        pending.removeAll()
        let sorted = resolved.values.sorted {
            if $0.serviceType != $1.serviceType { return $0.serviceType < $1.serviceType }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        completion(Array(sorted.prefix(60)))
    }

    nonisolated func netServiceBrowserWillSearch(_ browser: NetServiceBrowser) {}

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        let box = LCUncheckedSendable(value: service)
        MainActor.assumeIsolated {
            let service = box.value
            guard !finished else { return }
            let key = "\(service.type)|\(service.name)"
            guard resolved[key] == nil else { return }
            pending.insert(service)
            service.delegate = self
            service.resolve(withTimeout: min(timeoutSeconds, 3.0))
        }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        MainActor.assumeIsolated { finish() }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let box = LCUncheckedSendable(value: sender)
        MainActor.assumeIsolated {
            let sender = box.value
            pending.remove(sender)
            guard !finished else { return }
            let key = "\(sender.type)|\(sender.name)"
            let txt = sender.txtRecordData().flatMap { NetService.dictionary(fromTXTRecord: $0) }
                .map { dict in
                    dict.mapValues { data in
                        String(data: data, encoding: .utf8) ?? data.map { String(format: "%02x", $0) }.joined()
                    }
                } ?? [:]
            let ip = sender.addresses?.compactMap(Self.ipv4String).first
            let device = LCLANDiscoveredDevice(
                id: key,
                name: sender.name,
                serviceType: sender.type.replacingOccurrences(of: "._tcp.", with: ""),
                hostName: sender.hostName,
                ipAddress: ip,
                port: sender.port > 0 ? sender.port : nil,
                txtRecord: txt
            )
            resolved[key] = device
            sender.stop()
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        let box = LCUncheckedSendable(value: sender)
        MainActor.assumeIsolated {
            let sender = box.value
            pending.remove(sender)
            // Keep the service name even if resolving the address failed.
            let key = "\(sender.type)|\(sender.name)"
            if resolved[key] == nil {
                resolved[key] = LCLANDiscoveredDevice(
                    id: key,
                    name: sender.name,
                    serviceType: sender.type.replacingOccurrences(of: "._tcp.", with: ""),
                    hostName: nil, ipAddress: nil, port: nil, txtRecord: [:]
                )
            }
            sender.stop()
        }
    }

    private nonisolated static func ipv4String(from data: Data) -> String? {
        data.withUnsafeBytes { raw in
            guard raw.count >= MemoryLayout<sockaddr_in>.size else { return nil }
            let sa = raw.baseAddress!.assumingMemoryBound(to: sockaddr.self)
            guard sa.pointee.sa_family == AF_INET else { return nil }
            let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            var addr = sin.sin_addr
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(buffer.count)) != nil else { return nil }
            return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }
}

enum LCAgentLANDiscovery {
    @MainActor
    static func discover(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        if let message = LCAgentNetworkTools.localNetworkAccessError(for: "lan_devices") {
            return LCAgentToolExecutionOutcome(content: message, isError: true)
        }
        let rawTypes = trimmedArg(args, "service_types")
        let types = rawTypes.isEmpty ? LCLANDiscoverySession.defaultServiceTypes :
            rawTypes.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        let timeout = args["timeout_seconds"]?.doubleValue ?? 2.0
        let query = trimmedArg(args, "query").lowercased()

        let devices = await withCheckedContinuation { continuation in
            let session = LCLANDiscoverySession(serviceTypes: types, timeoutSeconds: timeout) { found in
                continuation.resume(returning: found)
            }
            session.start()
        }
        let filtered = query.isEmpty ? devices : devices.filter {
            $0.name.lowercased().contains(query)
                || $0.serviceType.lowercased().contains(query)
                || ($0.hostName?.lowercased().contains(query) ?? false)
                || ($0.ipAddress?.contains(query) ?? false)
        }
        var lines = ["Local Network Bonjour Devices (\(filtered.count) found):"]
        lines.append(contentsOf: filtered.isEmpty ? ["- (none discovered; check Wi-Fi and Local Network permission)"] : filtered.map(\.summary))
        lines.append("")
        lines.append("To reach a discovered service from the agent, enable Local Network Inspection and use web_fetch (GET/HEAD) or linux_exec (curl/ssh/python) with the listed host and port.")
        return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: lines.joined(separator: "\n")))
    }

    private static func trimmedArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
