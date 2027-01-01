//
//  LCSelfSignerDeviceBridge.swift
//  LiveContainerSwiftUI
//
//  Actor-isolated Swift 6 bridge over IDevice C FFI for RemotePairing,
//  RSD tunnels, pairing record inspection, and RPPairing wire probing.
//

import Darwin
import Foundation
import IDevice

// MARK: - Device Bridge Actor

actor LCSelfSignerDeviceBridge {
    static let shared = LCSelfSignerDeviceBridge()

    private static let defaultHost = "10.7.0.1"
    private static let defaultRPPairingPort: UInt16 = 49152
    private static let lockdownPort: UInt16 = 62078
    internal static let afcChunkSize = 256 * 1024

    private let ffiQueue = DispatchQueue(
        label: "com.kdt.livecontainer.selfsigner.idevice-ffi",
        qos: .userInitiated
    )
    internal let pairingQueue = DispatchQueue(
        label: "com.kdt.livecontainer.selfsigner.idevice-pairing",
        qos: .userInitiated
    )
    private let probeQueue = DispatchQueue(
        label: "com.kdt.livecontainer.selfsigner.rppairing-probe",
        qos: .utility,
        attributes: .concurrent
    )

    internal let activePairingCancellation = LCPairingCancellationBox()
    internal var activeLocationSession: LCLocationSimulationSessionBox?

    private init() {}

    // MARK: - Pairing Record Inspection (Non-Destructive)

    nonisolated func inspectPairingRecord(
        rpData: Data?,
        lockdownData: Data?
    ) -> (kind: LCPairingRecordKind, udid: String?, name: String?, model: String?) {
        let rpInfo = rpData.flatMap { Self.parsePairingPayload($0, expectRPPairing: true) }
        let ldInfo = lockdownData.flatMap { Self.parsePairingPayload($0, expectRPPairing: false) }

        let hasRP = rpInfo != nil
        let hasLD = ldInfo != nil
        let kind: LCPairingRecordKind
        switch (hasRP, hasLD) {
        case (true, true): kind = .both
        case (true, false): kind = .rpPairing
        case (false, true): kind = .lockdown
        case (false, false): kind = .none
        }

        let udid = rpInfo?.udid ?? ldInfo?.udid
        let name = rpInfo?.name ?? ldInfo?.name
        let model = rpInfo?.model ?? ldInfo?.model
        return (kind, udid, name, model)
    }

    /// Queries the device's hardware UniqueDeviceID (UDID) over RSD/lockdownd using an RPPairing record.
    func queryDeviceUDID(
        rpPairingData: Data,
        cachedPort: UInt16? = nil,
        peerHost: String? = nil
    ) async throws -> String {
        guard !rpPairingData.isEmpty else {
            throw LCSelfSignerError.missingPairingFile
        }
        if peerHost == nil { try await LCSelfSignerWireGuardServer.ensureLoopbackReady() }
        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort, host: peerHost ?? Self.defaultHost)

        return try await runBlockingFFI {
            defer { tunnel.close() }
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                throw LCSelfSignerError.tunnelFailed("Tunnel session closed unexpectedly.")
            }

            var clientPtr: OpaquePointer?
            try Self.checkFFI(
                lockdownd_connect_rsd(adapter, handshake, &clientPtr),
                context: "lockdownd_connect_rsd"
            )
            guard let rawClient = clientPtr else {
                throw LCSelfSignerError.tunnelFailed("Lockdownd client handle was null.")
            }
            let client = LCLockdowndClientBox(rawClient)

            var plistPtr: plist_t?
            try Self.checkFFI(
                "UniqueDeviceID".withCString { keyPtr in
                    lockdownd_get_value(client.handle, keyPtr, nil, &plistPtr)
                },
                context: "lockdownd_get_value"
            )
            guard let rawPlist = plistPtr else {
                throw LCSelfSignerError.tunnelFailed("Device did not return a UniqueDeviceID value.")
            }
            let plistBox = LCPlistBox(rawPlist)

            var rawStr: UnsafeMutablePointer<CChar>?
            plist_get_string_val(plistBox.handle, &rawStr)
            guard let rawStr else {
                throw LCSelfSignerError.tunnelFailed("UniqueDeviceID returned by lockdownd was not a string.")
            }
            defer { plist_mem_free(rawStr) }

            let udid = String(cString: rawStr).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !udid.isEmpty else {
                throw LCSelfSignerError.tunnelFailed("Device returned an empty UniqueDeviceID.")
            }
            return udid
        }
    }

    // MARK: - RemotePairing Port Resolution

    /// True when the RemotePairing service answers a handshake through the
    /// loopback tunnel. A reflected self-connection does not count: the probe
    /// rejects a socket whose local port is the port it dialed.
    func pairingServiceAnswers(
        host: String = "10.7.0.1",
        cachedPort: UInt16? = nil
    ) async -> Bool {
        // The readiness check must not scan all 16,000 ephemeral ports. The
        // service is on the cached port, 49152, or the port Bonjour advertises.
        // Every other caller passes the cached port; this one must too, or a
        // dynamic RSD port looks like a dead tunnel.
        (try? await resolveRPPairingPort(cachedPort: cachedPort, host: host, scanAllPorts: false)) != nil
    }

    func resolveRPPairingPort(
        cachedPort: UInt16?,
        host: String = "10.7.0.1",
        scanAllPorts: Bool = true
    ) async throws -> UInt16 {
        var triedPorts = Set<UInt16>([Self.lockdownPort])

        // 1. Check cached port first.
        if let cached = cachedPort, cached > 0, !triedPorts.contains(cached) {
            triedPorts.insert(cached)
            if await probeRPPairingPortAsync(host: host, port: cached, connectTimeout: 8.0, answerTimeout: 10.0) {
                return cached
            }
        }

        // 2. Check well-known default port 49152.
        if !triedPorts.contains(Self.defaultRPPairingPort) {
            triedPorts.insert(Self.defaultRPPairingPort)
            if await probeRPPairingPortAsync(host: host, port: Self.defaultRPPairingPort, connectTimeout: 8.0, answerTimeout: 10.0) {
                return Self.defaultRPPairingPort
            }
        }

        // 3. Browse Bonjour `_remotepairing._tcp.` for advertised dynamic ports.
        let bonjourPorts = await MainActor.run {
            LCRPPairingBonjourBrowser()
        }.discoverPorts(timeout: 2.0)

        for port in bonjourPorts where !triedPorts.contains(port) {
            triedPorts.insert(port)
            if await probeRPPairingPortAsync(host: host, port: port, connectTimeout: 8.0, answerTimeout: 10.0) {
                return port
            }
        }

        guard host == Self.defaultHost else {
            throw LCSelfSignerError.tunnelFailed("lc.nearby.retry".loc)
        }

        guard scanAllPorts else {
            throw LCSelfSignerError.tunnelFailed(
                "The RemotePairing service did not answer on \(host). Turn on Loopback in WireGuard and retry."
            )
        }

        // 4. Bounded parallel probe across ephemeral ports 49153...65535 (skipping 62078).
        let candidates = (49153...65535).compactMap { raw -> UInt16? in
            let p = UInt16(raw)
            return triedPorts.contains(p) ? nil : p
        }

        if let found = await scanRPPairingPorts(host: host, candidates: candidates, maxConcurrency: 32) {
            return found
        }

        // The port scan failed. Report what the loopback transport actually
        // did, instead of telling someone whose reflector is up to "verify
        // Wi-Fi and Loopback VPN are active".
        let route = await LCSelfSignerWireGuardServer.classifyLoopbackRouteBackendAsync()
        if route == .fullTunnelProxy {
            throw LCSelfSignerError.loopbackUnavailable(
                "A full-tunnel proxy owns the route to \(host), so the pairing service cannot answer through it. Exclude 10.7.0.0/24 from the proxy and retry."
            )
        }
        let probe = await LCSelfSignerWireGuardServer.shared.probeLoopback(timeout: 1.0)
        if probe.active {
            throw LCSelfSignerError.tunnelFailed(
                "The local loopback tunnel is up, but the device's RemotePairing service did not answer on \(host). On the other iPhone check Developer Mode and Wi-Fi; on this iPhone check that no proxy is filtering 10.7.0.0/24."
            )
        }
        throw LCSelfSignerError.tunnelFailed(
            "Unable to locate the iOS RemotePairing service on \(host). Turn on Loopback in WireGuard (or connect a /32 pairing tunnel such as LocalDevVPN) on Wi-Fi and retry."
        )
    }

    // MARK: - Reusable RPPairing Tunnel Entrypoints

    /// Opens an authenticated RemotePairing + RSD tunnel after verifying the loopback transport.
    /// Caller owns closing the returned `LCTunnelSessionBox` once long-lived services (e.g. JIT debug proxy) finish.
    internal func openRPPairingTunnel(
        rpPairingData: Data,
        cachedPort: UInt16? = nil,
        host: String = "10.7.0.1"
    ) async throws -> LCTunnelSessionBox {
        guard !rpPairingData.isEmpty else {
            throw LCSelfSignerError.missingPairingFile
        }
        try await LCSelfSignerWireGuardServer.ensureLoopbackReady()
        return try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort, host: host)
    }

    /// Executes a blocking IDevice FFI closure over a fresh RemotePairing + RSD tunnel and closes it automatically.
    internal func withRPPairingTunnel<T: Sendable>(
        rpPairingData: Data,
        cachedPort: UInt16? = nil,
        host: String = "10.7.0.1",
        _ body: @escaping @Sendable (_ adapter: OpaquePointer, _ handshake: OpaquePointer, _ resolvedPort: UInt16) throws -> T
    ) async throws -> (value: T, resolvedPort: UInt16) {
        let tunnel = try await openRPPairingTunnel(
            rpPairingData: rpPairingData,
            cachedPort: cachedPort,
            host: host
        )
        let resolvedPort = tunnel.resolvedPort
        let value: T = try await runBlockingFFI {
            defer { tunnel.close() }
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                throw LCSelfSignerError.tunnelFailed("Tunnel session closed unexpectedly.")
            }
            return try body(adapter, handshake, resolvedPort)
        }
        return (value, resolvedPort)
    }

    // MARK: - Tunnel Creation (tunnel_create_rppairing)

    internal func openTunnel(
        rpPairingData: Data,
        cachedPort: UInt16?,
        host: String = defaultHost
    ) async throws -> LCTunnelSessionBox {
        let hostLabel = deterministicHostLabel(for: rpPairingData)
        var lastError: Error?
        // iOS's pairing listener can reset the first connection while it is
        // coming up or after a port rotation. Retry in bounded rounds,
        // re-resolving the port so a stale cache never pins us to a dead one.
        for attempt in 0..<6 {
            if attempt > 0 {
                try await Task.sleep(for: .milliseconds(700))
                try Task.checkCancellation()
            }
            let useCache = attempt == 0 ? cachedPort : nil
            do {
                let port = try await resolveRPPairingPort(cachedPort: useCache, host: host)
                return try await dialRPPairingTunnel(
                    rpPairingData: rpPairingData,
                    host: host,
                    port: port,
                    hostLabel: hostLabel
                )
            } catch {
                lastError = error
                let raw = error.localizedDescription.lowercased()
                let transient = raw.contains("connection reset by peer")
                    || raw.contains("connectionreset")
                    || raw.contains("code 54")
                    || error is URLError
                guard transient else { throw error }
            }
        }
        let finalError = lastError ?? LCSelfSignerError.tunnelFailed("Unable to open the RemotePairing tunnel to \(host).")
        let raw = finalError.localizedDescription.lowercased()
        if raw.contains("connection reset by peer") || raw.contains("connectionreset")
            || raw.contains("code 54") {
            throw await Self.connectionResetDiagnosis(host: host)
        }
        throw finalError
    }

    private func dialRPPairingTunnel(
        rpPairingData: Data,
        host: String,
        port: UInt16,
        hostLabel: String
    ) async throws -> LCTunnelSessionBox {
        return try await runBlockingFFI {
            var pairingPtr: OpaquePointer?
            try rpPairingData.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else {
                    throw LCSelfSignerError.missingPairingFile
                }
                try Self.checkFFI(
                    rp_pairing_file_from_bytes(base, UInt(rpPairingData.count), &pairingPtr),
                    context: "rp_pairing_file_from_bytes"
                )
            }
            guard let rawPairing = pairingPtr else {
                throw LCSelfSignerError.tunnelFailed("Unable to parse RemotePairing record.")
            }
            let pairingBox = LCRpPairingFileBox(rawPairing)

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            guard host.withCString({ Darwin.inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
                throw LCSelfSignerError.tunnelFailed("Invalid loopback host IP '\(host)'.")
            }

            var adapterPtr: OpaquePointer?
            var handshakePtr: OpaquePointer?

            let err = withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    hostLabel.withCString { labelPtr in
                        tunnel_create_rppairing(
                            sockPtr,
                            socklen_t(MemoryLayout<sockaddr_in>.size),
                            labelPtr,
                            pairingBox.handle,
                            nil,
                            nil,
                            &adapterPtr,
                            &handshakePtr
                        )
                    }
                }
            }
            do {
                try Self.checkFFI(err, context: "tunnel_create_rppairing")
            } catch {
                if let handshakePtr { rsd_handshake_free(handshakePtr) }
                if let adapterPtr { adapter_free(adapterPtr) }
                throw error
            }

            guard let rawAdapter = adapterPtr, let rawHandshake = handshakePtr else {
                if let handshakePtr { rsd_handshake_free(handshakePtr) }
                if let adapterPtr { adapter_free(adapterPtr) }
                throw LCSelfSignerError.tunnelFailed("Tunnel creation succeeded without adapter/handshake handles.")
            }
            return LCTunnelSessionBox(adapter: rawAdapter, handshake: rawHandshake, resolvedPort: port)
            }
    }

    /// A TCP reset from the pairing listener is a route problem, not a bad
    /// pairing file. Report what the loopback transport actually did instead
    /// of the raw Rust errno.
    private static func connectionResetDiagnosis(host: String) async -> LCSelfSignerError {
        let route = await LCSelfSignerWireGuardServer.classifyLoopbackRouteBackendAsync()
        if route == .fullTunnelProxy {
            return .loopbackUnavailable(
                "A full-tunnel proxy owns the route to \(host) and reset the pairing connection. Disconnect it or exclude 10.7.0.0/24, then retry."
            )
        }
        let probe = await LCSelfSignerWireGuardServer.shared.probeLoopback(timeout: 1.0)
        if probe.active {
            return .tunnelFailed(
                "The loopback reflector answered, but the device's RemotePairing service reset the tunnel connection to \(host). Check that no other VPN or proxy is filtering 10.7.0.0/24 and that the device is on the same Wi-Fi with Developer Mode on. Pairing again will not fix a route problem."
            )
        }
        return .loopbackUnavailable(
            "The loopback route is down, so the pairing connection to \(host) was reset. Turn on Loopback in WireGuard (or connect a /32 pairing tunnel such as LocalDevVPN) on Wi-Fi and retry."
        )
    }

    private func deterministicHostLabel(for rpPairingData: Data) -> String {
        let info = inspectPairingRecord(rpData: rpPairingData, lockdownData: nil)
        if let udid = info.udid {
            let cleaned = udid.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            let short = String(String.UnicodeScalarView(cleaned).prefix(8)).uppercased()
            if !short.isEmpty {
                return "LiveContainer-\(short)"
            }
        }
        return "LiveContainer-Host"
    }

    // MARK: - Blocking FFI Queue Bridge

    internal func runBlockingFFI<T: Sendable>(
        on queue: DispatchQueue? = nil,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let targetQueue = queue ?? ffiQueue
        return try await withCheckedThrowingContinuation { continuation in
            targetQueue.async {
                do {
                    let result = try work()
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - RPPairing Wire Probe & Parallel Scanner

    private func probeRPPairingPortAsync(
        host: String,
        port: UInt16,
        connectTimeout: TimeInterval,
        answerTimeout: TimeInterval
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            probeQueue.async {
                let matched = Self.probeSingleRPPairingPort(
                    host: host,
                    port: port,
                    connectTimeout: connectTimeout,
                    answerTimeout: answerTimeout
                )
                continuation.resume(returning: matched)
            }
        }
    }

    private func scanRPPairingPorts(
        host: String,
        candidates: [UInt16],
        maxConcurrency: Int
    ) async -> UInt16? {
        guard !candidates.isEmpty else { return nil }
        return await withTaskGroup(of: UInt16?.self) { group in
            var nextIndex = 0
            let initialBatch = min(maxConcurrency, candidates.count)
            for _ in 0..<initialBatch {
                let port = candidates[nextIndex]
                nextIndex += 1
                group.addTask { [self] in
                    let ok = await self.probeRPPairingPortAsync(
                        host: host,
                        port: port,
                        connectTimeout: 2.0,
                        answerTimeout: 3.0
                    )
                    return ok ? port : nil
                }
            }

            while let result = await group.next() {
                if let matchedPort = result {
                    group.cancelAll()
                    return matchedPort
                }
                if nextIndex < candidates.count && !Task.isCancelled {
                    let port = candidates[nextIndex]
                    nextIndex += 1
                    group.addTask { [self] in
                        let ok = await self.probeRPPairingPortAsync(
                            host: host,
                            port: port,
                            connectTimeout: 0.35,
                            answerTimeout: 0.65
                        )
                        return ok ? port : nil
                    }
                }
            }
            return nil
        }
    }

    /// Probes a single TCP port for the iOS RemotePairing service.
    /// Rejects loopback simultaneous-open self-connects (`getsockname().port == port`)
    /// and verifies the framed RPPairing reply JSON contains `"response"`.
    private static func probeSingleRPPairingPort(
        host: String,
        port: UInt16,
        connectTimeout: TimeInterval,
        answerTimeout: TimeInterval
    ) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        guard flags >= 0, Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }

        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = port.bigEndian
        guard host.withCString({ Darwin.inet_pton(AF_INET, $0, &remote.sin_addr) }) == 1 else {
            return false
        }

        let rc = withUnsafePointer(to: &remote) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            guard errno == EINPROGRESS else { return false }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let waitMs = Int32(max(50, connectTimeout * 1000))
            guard Darwin.poll(&pfd, 1, waitMs) > 0, (pfd.revents & Int16(POLLOUT)) != 0 else {
                return false
            }
            var soErr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            guard Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0, soErr == 0 else {
                return false
            }
        }

        // Prevent loopback simultaneous-open self-connect.
        var local = sockaddr_in()
        var localLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &localLen)
            }
        }
        guard named == 0 else { return false }
        let localPort = UInt16(bigEndian: local.sin_port)
        if localPort == port {
            return false
        }

        // Send framed RPPairing handshake probe: "RPPairing" + uint16_be(len) + JSON.
        let bodyString = #"{"message":{"plain":{"_0":{"request":{"_0":{"handshake":{"_0":{"hostOptions":{"attemptPairVerify":true},"wireProtocolVersion":19}}}}}}},"originatedBy":"host","sequenceNumber":0}"#
        let bodyBytes = Array(bodyString.utf8)
        let magic = Array("RPPairing".utf8)
        var frame: [UInt8] = []
        frame.reserveCapacity(11 + bodyBytes.count)
        frame.append(contentsOf: magic)
        let lenBE = UInt16(bodyBytes.count).bigEndian
        withUnsafeBytes(of: lenBE) { frame.append(contentsOf: $0) }
        frame.append(contentsOf: bodyBytes)

        let deadline = ProcessInfo.processInfo.systemUptime + answerTimeout
        guard writeAllNonBlocking(fd: fd, bytes: frame, deadline: deadline) else {
            return false
        }

        guard let header = readExactNonBlocking(fd: fd, count: 11, deadline: deadline),
              Array(header[0..<9]) == magic else {
            return false
        }

        let payloadLen = (Int(header[9]) << 8) | Int(header[10])
        guard payloadLen > 0, payloadLen <= 65_535 else {
            return false
        }

        guard let replyBytes = readExactNonBlocking(fd: fd, count: payloadLen, deadline: deadline),
              let replyString = String(bytes: replyBytes, encoding: .utf8) else {
            return false
        }

        return replyString.contains("\"response\"")
    }

    private static func writeAllNonBlocking(fd: Int32, bytes: [UInt8], deadline: TimeInterval) -> Bool {
        var sent = 0
        while sent < bytes.count {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return false }

            let written = bytes.withUnsafeBytes { rawBuf -> ssize_t in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.send(fd, base.advanced(by: sent), bytes.count - sent, 0)
            }
            if written > 0 {
                sent += written
                continue
            }
            if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let rc = Darwin.poll(&pfd, 1, Int32(max(10, remaining * 1000)))
                if rc <= 0 { return false }
                continue
            }
            return false
        }
        return true
    }

    private static func readExactNonBlocking(fd: Int32, count: Int, deadline: TimeInterval) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return nil }

            let n = buffer.withUnsafeMutableBytes { rawBuf -> ssize_t in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.recv(fd, base.advanced(by: offset), count - offset, 0)
            }
            if n > 0 {
                offset += n
                continue
            }
            if n == 0 {
                return nil
            }
            if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let rc = Darwin.poll(&pfd, 1, Int32(max(10, remaining * 1000)))
                if rc <= 0 { return nil }
                continue
            }
            return nil
        }
        return buffer
    }

    // MARK: - Error Mapping & Pairing Record Parsing

    internal static func checkFFI(
        _ errorPtr: UnsafeMutablePointer<IdeviceFfiError>?,
        context: String,
        mapAsPairingError: Bool = false,
        mapAsInstallError: Bool = false,
        mapAsDDIError: Bool = false,
        mapAsLocationError: Bool = false
    ) throws {
        guard let errorPtr else { return }
        defer { idevice_error_free(errorPtr) }

        let code = errorPtr.pointee.code
        let subCode = errorPtr.pointee.sub_code
        let rawMsg = errorPtr.pointee.message.map { String(cString: $0) } ?? "code \(code)/\(subCode)"
        let cleanMsg = LCSelfSignerKeychain.scrubSensitiveTokens("\(context): \(rawMsg)")

        if mapAsPairingError {
            throw LCSelfSignerError.pairingFailed(cleanMsg)
        }
        if mapAsInstallError {
            throw LCSelfSignerError.installationFailed(cleanMsg)
        }
        if mapAsDDIError {
            throw LCSelfSignerError.ddiFailed(cleanMsg)
        }
        if mapAsLocationError {
            throw LCSelfSignerError.locationFailed(cleanMsg)
        }
        throw LCSelfSignerError.tunnelFailed(cleanMsg)
    }

    private struct ParsedPairingInfo {
        let udid: String?
        let name: String?
        let model: String?
    }

    private static func isValidRPPairingBytes(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        var pairingPtr: OpaquePointer?
        let err: UnsafeMutablePointer<IdeviceFfiError>? = data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else {
                return nil
            }
            return rp_pairing_file_from_bytes(base, UInt(data.count), &pairingPtr)
        }
        if let err {
            idevice_error_free(err)
            if let pairingPtr {
                rp_pairing_file_free(pairingPtr)
            }
            return false
        }
        guard let pairingPtr else {
            return false
        }
        rp_pairing_file_free(pairingPtr)
        return true
    }

    private static func parsePairingPayload(_ data: Data, expectRPPairing: Bool) -> ParsedPairingInfo? {
        guard !data.isEmpty else { return nil }

        var dict: [String: Any]?
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            dict = plist
        } else if let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
            dict = json
        }

        if expectRPPairing {
            // Validate authoritatively via IDevice FFI so any valid .rppairing accepted by IDevice is recognized.
            let validatedByFFI = isValidRPPairingBytes(data)
            let rpSignals = [
                "public_key",
                "private_key",
                "service_name",
                "udid",
                "remote_unlock_host_key",
                "client_key",
                "host_cert",
                "identifier",
                "alt_irk",
                "altIRK",
                "ed25519_key",
                "peer_public_key",
                "mac_address",
                "peer_info",
                "peerDeviceInfo"
            ]
            let matchesSignals = dict.map { root in
                rpSignals.contains(where: { root[$0] != nil })
                    || root["DeviceCertificate"] != nil
                    || root["HostPrivateKey"] != nil
            } ?? false

            guard validatedByFFI || matchesSignals else { return nil }

            guard let root = dict else {
                return ParsedPairingInfo(udid: nil, name: nil, model: nil)
            }
            return extractPairingMetadata(from: root)
        } else {
            guard let root = dict else { return nil }
            let ldSignals = ["HostID", "SystemBUID", "DeviceCertificate", "HostCertificate", "UDID", "UniqueDeviceID"]
            guard ldSignals.contains(where: { root[$0] != nil }) else { return nil }
            return extractPairingMetadata(from: root)
        }
    }

    private static func extractPairingMetadata(from root: [String: Any]) -> ParsedPairingInfo {
        let peer = (root["peer_info"] as? [String: Any])
            ?? (root["peerDeviceInfo"] as? [String: Any])
            ?? [:]

        let udid = firstNonEmptyString(
            root["udid"], root["UDID"], root["UniqueDeviceID"], root["remotepairing_udid"],
            peer["udid"], peer["UDID"], peer["UniqueDeviceID"]
        )
        let name = firstNonEmptyString(
            root["deviceName"], root["DeviceName"], root["name"], root["Name"],
            peer["name"], peer["deviceName"], peer["DeviceName"]
        )
        let model = firstNonEmptyString(
            root["model"], root["ProductType"], root["deviceModel"],
            peer["model"], peer["ProductType"]
        )
        return ParsedPairingInfo(udid: udid, name: name, model: model)
    }

    private static func firstNonEmptyString(_ candidates: Any?...) -> String? {
        for item in candidates {
            if let str = item as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }
}
