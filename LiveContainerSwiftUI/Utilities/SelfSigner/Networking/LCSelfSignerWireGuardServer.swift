//
//  LCSelfSignerWireGuardServer.swift
//  LiveContainerSwiftUI
//
//  Loopback WireGuard UDP server on `127.0.0.1:51820`, ephemeral TCP loopback
//  reflection probe, and network/routing diagnostics.
//

import Darwin
import Foundation

// MARK: - Loopback WireGuard UDP Server & Network Diagnostics

final class LCSelfSignerWireGuardServer: @unchecked Sendable {
    static let shared = LCSelfSignerWireGuardServer()

    static let listenHost = "127.0.0.1"
    static let listenPort: UInt16 = 51820
    static let loopbackTargetIP = "10.7.0.1"
    static let wireGuardLocalIP = "10.7.0.10"

    private static let serverPrivateKeyBase64 = "UI+sCDEketXDq6vOAidLe0mYiHogMh1TA2zg3CqlxEA="
    private static let clientPublicKeyBase64 = "ow01dGyrgRSrjln9bGb6fx0FwY5XKSVMTaoKQ2GDSkM="
    private static let defaultRouteProbeIP = "203.0.113.1"

    static let loopbackConfigText: String = """
    [Interface]
    PrivateKey = AIIeeUDvk3NeAFJ9BWCQvPJize/9WZibMnGJ/0rt5k4=
    Address = 10.7.0.10/24

    [Peer]
    PublicKey = kHDoekeYhBvfW9a9UQ+UCmpbG423eejTjcjW+DT+JF0=
    AllowedIPs = 10.7.0.1/32
    Endpoint = 127.0.0.1:51820
    """

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.kdt.livecontainer.selfsigner.wireguard", qos: .userInitiated)
    private let probeQueue = DispatchQueue(label: "com.kdt.livecontainer.selfsigner.loopback-probe", qos: .utility)

    private var socketFD: Int32 = -1
    private var generation: UInt64 = 0
    private var _isRunning = false
    private var _isPortOccupiedByOtherApp = false
    private var _reflectedPacketCount: UInt64 = 0

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRunning
    }

    var isPortOccupiedByOtherApp: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isPortOccupiedByOtherApp
    }

    var reflectedPacketCount: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _reflectedPacketCount
    }

    private init() {}

    deinit {
        stop()
    }

    // MARK: - Lifecycle

    /// Starts the WireGuard loopback reflector on UDP `127.0.0.1:51820`.
    /// Automatically restarts if iOS reclaimed the underlying socket after background suspension.
    @discardableResult
    func start() -> Bool {
        lock.lock()
        if _isRunning && socketFD >= 0 && Self.isSocketAlive(socketFD) {
            lock.unlock()
            return true
        }
        // Clean up any reclaimed or stale socket before binding anew.
        if socketFD >= 0 {
            Darwin.close(socketFD)
            socketFD = -1
            _isRunning = false
        }

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            _isPortOccupiedByOtherApp = false
            lock.unlock()
            return false
        }

        var reuseAddr: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuseAddr, socklen_t(MemoryLayout<Int32>.size))

        var bufSize: Int32 = 4 << 20
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Self.listenPort.bigEndian
        _ = Self.listenHost.withCString { Darwin.inet_pton(AF_INET, $0, &addr.sin_addr) }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if bindResult != 0 {
            let err = errno
            Darwin.close(fd)
            _isRunning = false
            _isPortOccupiedByOtherApp = (err == EADDRINUSE)
            lock.unlock()
            return false
        }

        generation &+= 1
        let activeGeneration = generation
        socketFD = fd
        _isRunning = true
        _isPortOccupiedByOtherApp = false
        lock.unlock()

        ioQueue.async { [weak self] in
            self?.runPacketLoop(fd: fd, expectedGeneration: activeGeneration)
        }
        return true
    }

    func stop() {
        lock.lock()
        generation &+= 1
        let fd = socketFD
        socketFD = -1
        _isRunning = false
        lock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    /// Releases `127.0.0.1:51820` when entering background without an active signing/pairing/location session.
    func stopIfIdle(hasActiveSession: Bool) {
        guard !hasActiveSession else { return }
        stop()
    }

    func exportLoopbackConfigFile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Loopback", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("Loopback.conf")
        try Self.loopbackConfigText.write(to: fileURL, atomically: true, encoding: .utf8)
        return fileURL
    }

    // MARK: - Loopback Probe & Diagnostics

    static func ensureLoopbackReady(timeout: TimeInterval = 3.0) async throws {
        let server = LCSelfSignerWireGuardServer.shared
        let netState = server.currentNetworkState()
        if netState.isCellularOnly && !netState.isOnWiFi {
            throw LCSelfSignerError.cellularOnlyNeedsWiFi
        }

        let cachedPort = await MainActor.run { LCSelfSignerManager.shared.pairingStatus.cachedRPPairingPort }
        let bridge = LCSelfSignerDeviceBridge.shared

        // Prefer the real pairing service, including the cached dynamic port.
        // A reflected self-connection is not proof, but the route check below
        // is a bounded fallback when Bonjour isn't advertising through the
        // tunnel or the device is mid-handshake.
        if await bridge.pairingServiceAnswers(cachedPort: cachedPort) {
            return
        }

        // Don't start our reflector underneath a proxy that already owns the
        // route to the pairing address. Starting it would not change the route
        // and would make later diagnostics claim our reflector is active.
        if await Self.classifyLoopbackRouteBackendAsync() == .fullTunnelProxy {
            throw LCSelfSignerError.loopbackUnavailable("A full-tunnel proxy owns the route to 10.7.0.1, so the pairing service cannot answer through it.")
        }

        let started = server.start()
        if !started {
            if await bridge.pairingServiceAnswers(cachedPort: cachedPort) {
                return
            }
            if server.isPortOccupiedByOtherApp {
                throw LCSelfSignerError.wireGuardPortInUse
            }
            throw LCSelfSignerError.loopbackUnavailable("Unable to start the local WireGuard loopback reflector.")
        }

        if await bridge.pairingServiceAnswers(cachedPort: cachedPort) {
            return
        }
        // Restores the bounded route probe removed in 870e658. Reflection
        // through the loopback tunnel means the route exists even when the
        // pairing service is temporarily silent; never treat a proxy as a
        // working route.
        let route = await Self.classifyLoopbackRouteBackendAsync()
        if route == .fullTunnelProxy {
            throw LCSelfSignerError.loopbackUnavailable("A full-tunnel proxy owns the route to 10.7.0.1, so the pairing service cannot answer through it.")
        }
        let probe = await server.probeLoopback(timeout: min(timeout, 1.0))
        guard probe.active, probe.backend != .fullTunnelProxy else {
            throw LCSelfSignerError.loopbackUnavailable("Loopback tunnel did not answer probe after starting WireGuard reflector.")
        }
    }

    func probeLoopback(timeout: TimeInterval = 3.0) async -> (active: Bool, backend: LCLoopbackBackend) {
        if !isRunning {
            _ = start()
        }
        let packetsBefore = reflectedPacketCount

        return await withCheckedContinuation { continuation in
            probeQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: (false, .none))
                    return
                }
                let tcpReflected = Self.performTCPLoopbackProbe(
                    targetIP: Self.loopbackTargetIP,
                    timeout: max(0.3, timeout)
                )
                let detected = Self.classifyLoopbackRouteBackend(targetIP: Self.loopbackTargetIP)
                // A proxy that owns the route wins over our packet counter.
                // Our reflector answering underneath it does not make the
                // pairing address reachable.
                if detected == .fullTunnelProxy {
                    continuation.resume(returning: (false, .fullTunnelProxy))
                    return
                }
                guard tcpReflected else {
                    continuation.resume(returning: (detected == .none ? (false, .none) : (true, detected)))
                    return
                }

                let packetsAfter = self.reflectedPacketCount
                if packetsAfter > packetsBefore || self.isRunning {
                    continuation.resume(returning: (true, .wireGuardReflector))
                    return
                }
                continuation.resume(returning: (true, detected == .none ? .none : detected))
            }
        }
    }

    /// Runs the loopback/network diagnostics off the main actor so refreshing
    /// Self-Signer status never stalls the UI. Pure diagnostics does not start
    /// the foreground-only UDP reflector.
    nonisolated static func probeLoopbackAsync(
        timeout: TimeInterval = 1.5,
        startReflectorIfNeeded: Bool = false
    ) async -> (active: Bool, backend: LCLoopbackBackend, isOnWiFi: Bool, isCellularOnly: Bool, developerModeEnabled: Bool?) {
        let server = LCSelfSignerWireGuardServer.shared
        return await withCheckedContinuation { continuation in
            server.probeQueue.async {
                let netState = server.currentNetworkState()
                let routeBackend = Self.classifyLoopbackRouteBackend(targetIP: Self.loopbackTargetIP)
                // Classify before starting anything. A proxy that owns the
                // route makes starting our reflector pointless and misleading.
                if startReflectorIfNeeded && !server.isRunning && routeBackend != .fullTunnelProxy {
                    _ = server.start()
                }
                let packetsBefore = server.reflectedPacketCount
                let tcpReflected = routeBackend == .fullTunnelProxy
                    ? false
                    : Self.performTCPLoopbackProbe(
                        targetIP: Self.loopbackTargetIP,
                        timeout: max(0.3, timeout)
                    )
                let active: Bool
                let backend: LCLoopbackBackend
                if routeBackend == .fullTunnelProxy {
                    active = false
                    backend = .fullTunnelProxy
                } else if tcpReflected {
                    backend = server.reflectedPacketCount > packetsBefore || server.isRunning
                        ? .wireGuardReflector
                        : (routeBackend != .none ? routeBackend : .none)
                    active = true
                } else if !startReflectorIfNeeded, routeBackend != .none {
                    active = true
                    backend = routeBackend
                } else {
                    active = false
                    backend = .none
                }
                continuation.resume(returning: (
                    active, backend, netState.isOnWiFi,
                    netState.isCellularOnly, netState.developerModeEnabled
                ))
            }
        }
    }

    func currentNetworkState() -> (isOnWiFi: Bool, isCellularOnly: Bool, developerModeEnabled: Bool?) {
        var isOnWiFi = false
        var hasCellular = false

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        if Darwin.getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr {
            defer { Darwin.freeifaddrs(first) }
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let current = cursor {
                defer { cursor = current.pointee.ifa_next }
                let flags = Int32(current.pointee.ifa_flags)
                guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
                guard let namePtr = current.pointee.ifa_name,
                      let addrPtr = current.pointee.ifa_addr else {
                    continue
                }
                let name = String(cString: namePtr)
                let family = Int32(addrPtr.pointee.sa_family)

                if name.hasPrefix("en"), family == AF_INET {
                    let ip = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                        UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                    }
                    // Exclude 0.0.0.0 and link-local 169.254.0.0/16.
                    if ip != 0 && (ip >> 16) != 0xA9FE {
                        isOnWiFi = true
                    }
                } else if name.hasPrefix("pdp_ip") {
                    if family == AF_INET {
                        let ip = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                            UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                        }
                        if ip != 0 && (ip >> 16) != 0xA9FE {
                            hasCellular = true
                        }
                    } else if family == AF_INET6 {
                        let addr6 = addrPtr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                            $0.pointee.sin6_addr
                        }
                        if Self.isGlobalIPv6(addr6) {
                            hasCellular = true
                        }
                    }
                }
            }
        }

        let isCellularOnly = hasCellular && !isOnWiFi
        let developerModeEnabled = Self.queryDeveloperModeStatus()
        return (isOnWiFi, isCellularOnly, developerModeEnabled)
    }

    // MARK: - UDP Packet Loop

    private func runPacketLoop(fd: Int32, expectedGeneration: UInt64) {
        let engine = LCWireGuardNoiseEngine(
            serverPrivateKeyBase64: Self.serverPrivateKeyBase64,
            clientPublicKeyBase64: Self.clientPublicKeyBase64
        )
        var buffer = [UInt8](repeating: 0, count: 65_536)

        while true {
            guard isGenerationActive(expectedGeneration) else { break }

            var senderAddr = sockaddr_storage()
            var senderLen = socklen_t(MemoryLayout<sockaddr_storage>.size)

            let received = buffer.withUnsafeMutableBytes { rawBuf -> ssize_t in
                guard let base = rawBuf.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &senderAddr) { addrPtr in
                    addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.recvfrom(fd, base, rawBuf.count, 0, sockPtr, &senderLen)
                    }
                }
            }

            if received < 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
                    continue
                }
                // Socket closed or reclaimed by OS.
                break
            }

            guard received > 0 else { continue }
            let incoming = Array(buffer[0..<received])
            guard let response = engine.handlePacket(incoming) else { continue }

            let countSnapshot = engine.reflectedPackets
            lock.lock()
            _reflectedPacketCount = countSnapshot
            lock.unlock()

            _ = response.withUnsafeBytes { rawResp -> ssize_t in
                guard let base = rawResp.baseAddress else { return -1 }
                return withUnsafePointer(to: &senderAddr) { addrPtr in
                    addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.sendto(fd, base, rawResp.count, 0, sockPtr, senderLen)
                    }
                }
            }
        }

        lock.lock()
        if generation == expectedGeneration {
            _isRunning = false
            if socketFD == fd {
                Darwin.close(fd)
                socketFD = -1
            }
        }
        lock.unlock()
    }

    private func isGenerationActive(_ expectedGeneration: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRunning && generation == expectedGeneration
    }

    private static func isSocketAlive(_ fd: Int32) -> Bool {
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let rc = withUnsafeMutablePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        return rc == 0 && UInt16(bigEndian: local.sin_port) == listenPort
    }

    // MARK: - Ephemeral TCP Loopback Reflection Probe

    private static func performTCPLoopbackProbe(targetIP: String, timeout: TimeInterval) -> Bool {
        let listenerFD = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard listenerFD >= 0 else { return false }
        defer { Darwin.close(listenerFD) }

        var reuse: Int32 = 1
        _ = Darwin.setsockopt(listenerFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        _ = setNonBlocking(listenerFD)

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_addr.s_addr = INADDR_ANY.bigEndian
        bindAddr.sin_port = 0

        let bound = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenerFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(listenerFD, 4) == 0 else { return false }

        var actualAddr = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &actualAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listenerFD, $0, &actualLen)
            }
        }
        guard gotName == 0 else { return false }
        let listenerPort = UInt16(bigEndian: actualAddr.sin_port)
        guard listenerPort != 0 else { return false }

        let now = ProcessInfo.processInfo.systemUptime
        let overallDeadline = now + max(0.3, timeout)
        let firstAttemptBudget = min(1.4, max(0.3, timeout * 0.5))
        let firstDeadline = min(overallDeadline, now + firstAttemptBudget)

        if attemptTCPLoopbackConnect(
            listenerFD: listenerFD,
            listenerPort: listenerPort,
            targetIP: targetIP,
            deadline: firstDeadline
        ) {
            return true
        }

        // On cold launch, the first SYN may trigger an active WireGuard re-handshake and be dropped
        // while Darwin waits for its 1.0s SYN RTO. Pause briefly and retry once within budget.
        let remainingAfterFirst = overallDeadline - ProcessInfo.processInfo.systemUptime
        guard remainingAfterFirst > 0.25 else {
            return false
        }

        let retryDelay = min(0.6, max(0.05, remainingAfterFirst - 0.2))
        Darwin.usleep(useconds_t(retryDelay * 1_000_000))

        guard ProcessInfo.processInfo.systemUptime < overallDeadline else {
            return false
        }

        return attemptTCPLoopbackConnect(
            listenerFD: listenerFD,
            listenerPort: listenerPort,
            targetIP: targetIP,
            deadline: overallDeadline
        )
    }

    private static func attemptTCPLoopbackConnect(
        listenerFD: Int32,
        listenerPort: UInt16,
        targetIP: String,
        deadline: TimeInterval
    ) -> Bool {
        let clientFD = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard clientFD >= 0 else { return false }
        defer { Darwin.close(clientFD) }
        _ = setNonBlocking(clientFD)

        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = listenerPort.bigEndian
        guard targetIP.withCString({ Darwin.inet_pton(AF_INET, $0, &remote.sin_addr) }) == 1 else {
            return false
        }

        let connectRC = withUnsafePointer(to: &remote) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(clientFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connectRC != 0 && errno != EINPROGRESS {
            return false
        }

        var clientConnected = (connectRC == 0)

        while ProcessInfo.processInfo.systemUptime < deadline {
            let remainingMs = Int32(max(10, min(500, (deadline - ProcessInfo.processInfo.systemUptime) * 1000)))
            var pfds = [
                pollfd(fd: listenerFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: clientFD, events: clientConnected ? 0 : Int16(POLLOUT), revents: 0)
            ]
            let ready = Darwin.poll(&pfds, nfds_t(pfds.count), remainingMs)
            if ready < 0 {
                if errno == EINTR { continue }
                return false
            }
            if ready == 0 { continue }

            if !clientConnected && (pfds[1].revents & Int16(POLLOUT | POLLERR | POLLHUP)) != 0 {
                var soErr: Int32 = 0
                var soLen = socklen_t(MemoryLayout<Int32>.size)
                _ = Darwin.getsockopt(clientFD, SOL_SOCKET, SO_ERROR, &soErr, &soLen)
                if soErr != 0 {
                    return false
                }
                clientConnected = true
            }

            if (pfds[0].revents & Int16(POLLIN)) != 0 {
                var peerAddr = sockaddr_in()
                var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let acceptedFD = withUnsafeMutablePointer(to: &peerAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(listenerFD, $0, &peerLen)
                    }
                }
                if acceptedFD >= 0 {
                    defer { Darwin.close(acceptedFD) }
                    if let peerIP = ipv4String(peerAddr.sin_addr), peerIP == targetIP {
                        return true
                    }
                }
            }
        }

        return false
    }

    // MARK: - Routing Table Classification (WireGuard vs LocalDevVPN /32 utun*)

    /// Route classification opens sockets, so callers on the main actor must
    /// use this instead of the synchronous classifier.
    private static func classifyLoopbackRouteBackendAsync() async -> LCLoopbackBackend {
        await withCheckedContinuation { continuation in
            shared.probeQueue.async {
                continuation.resume(returning: classifyLoopbackRouteBackend(targetIP: loopbackTargetIP))
            }
        }
    }

    private static func classifyLoopbackRouteBackend(targetIP: String) -> LCLoopbackBackend {
        guard let sourceIP = udpRouteSourceIP(to: targetIP) else {
            return .none
        }
        let defaultSource = udpRouteSourceIP(to: defaultRouteProbeIP)

        let tunnelInterfaces = activeTunnelIPv4Interfaces()
        guard tunnelInterfaces.contains(where: { $0.ipv4 == sourceIP }) else {
            return .none
        }

        // Our own loopback profile uses 10.7.0.10 regardless of what else routes.
        if sourceIP == wireGuardLocalIP {
            return .wireGuardReflector
        }
        // A tunnel that carries only the loopback target (and not the default
        // route) is a /32 pairing tunnel such as LocalDevVPN.
        if defaultSource != sourceIP {
            return .localDevVPN
        }
        // The same tunnel owns the default route, so it is a full-tunnel proxy.
        // It is not a pairing tunnel and must not be reported as one.
        return .fullTunnelProxy
    }

    private static func udpRouteSourceIP(to destinationIP: String) -> String? {
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = UInt16(9).bigEndian
        guard destinationIP.withCString({ Darwin.inet_pton(AF_INET, $0, &remote.sin_addr) }) == 1 else {
            return nil
        }

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        let connected = withUnsafePointer(to: &remote) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return nil }

        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard named == 0, local.sin_addr.s_addr != 0 else { return nil }
        return ipv4String(local.sin_addr)
    }

    private static func activeTunnelIPv4Interfaces() -> [(name: String, ipv4: String)] {
        var results: [(name: String, ipv4: String)] = []
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard Darwin.getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return results
        }
        defer { Darwin.freeifaddrs(first) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  let namePtr = current.pointee.ifa_name,
                  let addrPtr = current.pointee.ifa_addr,
                  Int32(addrPtr.pointee.sa_family) == AF_INET else {
                continue
            }
            let name = String(cString: namePtr)
            guard name.hasPrefix("utun") || name.hasPrefix("ipsec") else { continue }
            let sinAddr = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            if let ip = ipv4String(sinAddr) {
                results.append((name: name, ipv4: ip))
            }
        }
        return results
    }

    private static func ipv4String(_ addr: in_addr) -> String? {
        var mutableAddr = addr
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard Darwin.inet_ntop(AF_INET, &mutableAddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        let endIndex = buffer.firstIndex(of: 0) ?? buffer.count
        return String(decoding: buffer[..<endIndex].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func isGlobalIPv6(_ addr: in6_addr) -> Bool {
        var copy = addr
        return withUnsafeBytes(of: &copy) { raw -> Bool in
            guard raw.count == 16 else { return false }
            let b0 = raw[0]
            let b1 = raw[1]
            // Reject unspecified (::) and loopback (::1).
            let allFirst15Zero = (0..<15).allSatisfy { raw[$0] == 0 }
            if allFirst15Zero && (raw[15] == 0 || raw[15] == 1) {
                return false
            }
            // Reject link-local fe80::/10 and multicast ff00::/8.
            if b0 == 0xFE && (b1 & 0xC0) == 0x80 {
                return false
            }
            if b0 == 0xFF {
                return false
            }
            return true
        }
    }

    private static func queryDeveloperModeStatus() -> Bool? {
        var status: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let rc = Darwin.sysctlbyname("security.mac.amfi.developer_mode_status", &status, &size, nil, 0)
        guard rc == 0 else { return nil }
        return status != 0
    }

    private static func setNonBlocking(_ fd: Int32) -> Bool {
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        guard flags >= 0 else { return false }
        return Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0
    }
}
