//
//  LCSelfSignerDeviceBridge.swift
//  LiveContainerSwiftUI
//
//  Actor-isolated Swift 6 bridge over IDevice C FFI for RemotePairing,
//  RSD tunnels, Misagent profiles, AFC + InstallationProxy sideloading,
//  Cryptex1 Developer Disk Image mounting, and Location Simulation.
//

import AVFAudio
import Darwin
import Foundation
import IDevice
#if canImport(UIKit)
import UIKit
#endif

// MARK: - RAII Handle Boxes

private final class LCRpPairingFileBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    deinit {
        if let handle {
            rp_pairing_file_free(handle)
        }
    }
}

private final class LCAdapterBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    deinit {
        if let handle {
            adapter_free(handle)
        }
    }
}

private final class LCRsdHandshakeBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    deinit {
        if let handle {
            rsd_handshake_free(handle)
        }
    }
}

/// Retains both RSD handshake and its backing adapter, guaranteeing
/// `rsd_handshake_free` executes before `adapter_free`.
internal final class LCTunnelSessionBox: @unchecked Sendable {
    let resolvedPort: UInt16
    private var handshakeBox: LCRsdHandshakeBox?
    private var adapterBox: LCAdapterBox?

    var adapter: OpaquePointer? { adapterBox?.handle }
    var handshake: OpaquePointer? { handshakeBox?.handle }

    init(adapter: OpaquePointer, handshake: OpaquePointer, resolvedPort: UInt16) {
        self.adapterBox = LCAdapterBox(adapter)
        self.handshakeBox = LCRsdHandshakeBox(handshake)
        self.resolvedPort = resolvedPort
    }

    func close() {
        handshakeBox = nil
        adapterBox = nil
    }

    deinit {
        close()
    }
}

private final class LCMisagentClientBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    deinit {
        if let handle {
            misagent_client_free(handle)
        }
    }
}

private final class LCLockdowndClientBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    deinit {
        if let handle {
            lockdownd_client_free(handle)
        }
    }
}

private final class LCAfcClientBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    deinit {
        if let handle {
            afc_client_free(handle)
        }
    }
}

private final class LCAfcFileBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    @discardableResult
    func close() -> UnsafeMutablePointer<IdeviceFfiError>? {
        guard let current = handle else { return nil }
        handle = nil
        return afc_file_close(current)
    }

    deinit {
        if let current = handle {
            let err = afc_file_close(current)
            if let err {
                idevice_error_free(err)
            }
        }
    }
}

private final class LCInstallationProxyClientBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    deinit {
        if let handle {
            installation_proxy_client_free(handle)
        }
    }
}

private final class LCPairableHostBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    deinit {
        if let handle {
            pairable_host_free(handle)
        }
    }
}

private final class LCCryptex1AssetsBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    deinit {
        if let handle {
            cryptex1_assets_free(handle)
        }
    }
}

private final class LCRemoteServerBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    deinit {
        if let handle {
            remote_server_free(handle)
        }
    }
}

/// Retains `LocationSimulationHandle` together with its parent `RemoteServerHandle`
/// and `LCTunnelSessionBox`, freeing strictly in reverse dependency order so
/// `RemoteServerHandle` outlives `location_simulation_free`.
private final class LCLocationSimulationSessionBox: @unchecked Sendable {
    var locationHandle: OpaquePointer?
    private var remoteServerBox: LCRemoteServerBox?
    private var tunnelBox: LCTunnelSessionBox?
    let resolvedPort: UInt16

    init(
        locationHandle: OpaquePointer,
        remoteServerBox: LCRemoteServerBox,
        tunnelBox: LCTunnelSessionBox
    ) {
        self.locationHandle = locationHandle
        self.remoteServerBox = remoteServerBox
        self.tunnelBox = tunnelBox
        self.resolvedPort = tunnelBox.resolvedPort
    }

    func close() {
        if let loc = locationHandle {
            locationHandle = nil
            location_simulation_free(loc)
        }
        remoteServerBox = nil
        tunnelBox?.close()
        tunnelBox = nil
    }

    deinit {
        close()
    }
}

private final class LCPlistBox: @unchecked Sendable {
    var handle: plist_t?

    init(_ handle: plist_t) {
        self.handle = handle
    }

    deinit {
        if let handle {
            plist_free(handle)
        }
    }
}

// MARK: - Non-Capturing C Callback Boxes & Trampolines

private final class LCInstallProgressBox: @unchecked Sendable {
    let handler: @Sendable (UInt64) -> Void

    init(_ handler: @escaping @Sendable (UInt64) -> Void) {
        self.handler = handler
    }
}

private let lcInstallProgressTrampoline: @convention(c) (UInt64, UnsafeMutableRawPointer?) -> Void = { progress, context in
    guard let context else { return }
    let box = Unmanaged<LCInstallProgressBox>.fromOpaque(context).takeUnretainedValue()
    box.handler(progress)
}

private final class LCPairingPINBox: @unchecked Sendable {
    let handler: @Sendable (String) -> Void

    init(_ handler: @escaping @Sendable (String) -> Void) {
        self.handler = handler
    }
}

private let lcPairingPINTrampoline: @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void = { pinPtr, context in
    guard let pinPtr, let context else { return }
    let box = Unmanaged<LCPairingPINBox>.fromOpaque(context).takeUnretainedValue()
    box.handler(String(cString: pinPtr))
}

// MARK: - Pairing Cancellation & Advertising State

private final class LCPairingCancellationState: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false
    private var listenFD: Int32 = -1
    private var activeClientFD: Int32 = -1

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _cancelled
    }

    func setListenFD(_ fd: Int32) {
        lock.lock()
        let alreadyCancelled = _cancelled
        listenFD = fd
        lock.unlock()
        if alreadyCancelled && fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    func setActiveClientFD(_ fd: Int32) {
        lock.lock()
        let alreadyCancelled = _cancelled
        activeClientFD = fd
        lock.unlock()
        if alreadyCancelled && fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
        }
    }

    func clearListenFD() {
        lock.lock()
        listenFD = -1
        lock.unlock()
    }

    func clearActiveClientFD() {
        lock.lock()
        activeClientFD = -1
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        _cancelled = true
        let lfd = listenFD
        let cfd = activeClientFD
        lock.unlock()

        if cfd >= 0 {
            Darwin.shutdown(cfd, SHUT_RDWR)
        }
        if lfd >= 0 {
            Darwin.shutdown(lfd, SHUT_RDWR)
        }
    }
}

// MARK: - Silent AVAudioEngine Background Keep-Alive (iOS 27+)

@MainActor
internal final class LCSelfSignerAudioKeepAlive {
    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private var isActive = false
    private var isInterrupted = false
    private var observers: [NSObjectProtocol] = []
    private var retryTask: Task<Void, Never>?

    func start() {
        guard !isActive else { return }
        guard startPlayback() else {
            releaseSession()
            return
        }
        isActive = true
        installObservers()
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        isInterrupted = false
        retryTask?.cancel()
        retryTask = nil
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        stopPlayback()
        if player.engine != nil {
            engine.detach(player)
        }
        releaseSession()
    }

    private func startPlayback() -> Bool {
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            #endif

            let format = engine.outputNode.inputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                return false
            }
            if player.engine == nil {
                engine.attach(player)
            }
            try engine.connectNode(player, to: engine.mainMixerNode, format: format)

            let frameCount = AVAudioFrameCount(format.sampleRate)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
                return false
            }
            buffer.frameLength = frameCount

            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            try player.playAudio()
            return true
        } catch {
            stopPlayback()
            return false
        }
    }

    private func stopPlayback() {
        if player.engine != nil {
            player.stop()
        }
        engine.stop()
    }

    private var isPlaying: Bool {
        engine.isRunning && player.isPlaying
    }

    private func scheduleResume(force: Bool = false) {
        guard isActive, !isInterrupted, force || !isPlaying else { return }
        retryTask?.cancel()
        retryTask = nil
        if restartPlayback() { return }
        retryTask = Task { [weak self] in
            for delay in [0.5, 1.0, 2.0] {
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled, self.isActive, !self.isInterrupted, !self.isPlaying else {
                    return
                }
                if self.restartPlayback() { return }
            }
        }
    }

    private func restartPlayback() -> Bool {
        stopPlayback()
        return startPlayback()
    }

    private func handleDeactivated() {
        guard isActive, !isInterrupted else { return }
        isInterrupted = true
        retryTask?.cancel()
        retryTask = nil
    }

    private func handleResumptionRecommended() {
        let wasInterrupted = isInterrupted
        isInterrupted = false
        scheduleResume(force: wasInterrupted)
    }

    private func handleMediaServicesReset() {
        guard isActive else { return }
        engine = AVAudioEngine()
        player = AVAudioPlayerNode()
        isInterrupted = false
        scheduleResume(force: true)
    }

    private func installObservers() {
        let center = NotificationCenter.default
        func addSimpleObserver(
            _ name: Notification.Name,
            object: Any? = nil,
            _ handler: @escaping @MainActor (LCSelfSignerAudioKeepAlive) -> Void
        ) {
            let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    handler(self)
                }
            }
            observers.append(token)
        }

        #if os(iOS)
        let deactivatedToken = center.addObserver(
            forName: AVAudioSession.didBecomeInactiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            let isExternal = context?.source != .app
            MainActor.assumeIsolated {
                guard let self, isExternal else { return }
                self.handleDeactivated()
            }
        }
        observers.append(deactivatedToken)

        addSimpleObserver(AVAudioSession.resumptionRecommendationNotification) { me in
            me.handleResumptionRecommended()
        }
        addSimpleObserver(AVAudioSession.routeChangeNotification) { me in
            me.scheduleResume()
        }
        addSimpleObserver(AVAudioSession.mediaServicesWereResetNotification) { me in
            me.handleMediaServicesReset()
        }
        #endif

        addSimpleObserver(.AVAudioEngineConfigurationChange, object: engine) { me in
            me.scheduleResume()
        }
        #if canImport(UIKit)
        addSimpleObserver(UIApplication.didBecomeActiveNotification) { me in
            me.isInterrupted = false
            me.scheduleResume()
        }
        #endif
    }

    private func releaseSession() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: [.notifyOthersOnDeactivation])
        try? session.setCategory(.ambient)
        #endif
    }
}

// MARK: - Bonjour Advertiser & Browser Helpers

@MainActor
private final class LCPairableHostAdvertiser {
    private var service: NetService?

    func publish(serviceID: String, port: Int32, txtRecords: [String: Data]) {
        stop()
        let netService = NetService(
            domain: "",
            type: "_remotepairing-pairable-host._tcp.",
            name: serviceID,
            port: port
        )
        netService.setTXTRecord(NetService.data(fromTXTRecord: txtRecords))
        netService.publish()
        self.service = netService
    }

    func stop() {
        service?.stop()
        service = nil
    }
}

@MainActor
private final class LCRPPairingBonjourBrowser: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var resolvingServices: [NetService] = []
    private var discoveredPorts: [UInt16] = []
    private var seenPorts = Set<UInt16>()
    private var continuation: CheckedContinuation<[UInt16], Never>?
    private var timeoutTask: Task<Void, Never>?

    func discoverPorts(timeout: TimeInterval = 2.0) async -> [UInt16] {
        await withCheckedContinuation { cont in
            self.continuation = cont
            self.browser.delegate = self
            self.browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
            self.timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                self?.finish()
            }
        }
    }

    private func finish() {
        timeoutTask?.cancel()
        timeoutTask = nil
        browser.stop()
        browser.delegate = nil
        for service in resolvingServices {
            service.stop()
            service.delegate = nil
        }
        resolvingServices.removeAll()
        if let cont = continuation {
            continuation = nil
            cont.resume(returning: discoveredPorts)
        }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        nonisolated(unsafe) let foundService = service
        MainActor.assumeIsolated {
            foundService.delegate = self
            resolvingServices.append(foundService)
            foundService.resolve(withTimeout: 1.5)
        }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        MainActor.assumeIsolated {
            finish()
        }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let resolvedPort = sender.port
        MainActor.assumeIsolated {
            if resolvedPort > 0 && resolvedPort <= Int(UInt16.max) {
                let port = UInt16(resolvedPort)
                if port != 62078 && seenPorts.insert(port).inserted {
                    discoveredPorts.append(port)
                }
            }
        }
    }
}

// MARK: - Device Bridge Actor

actor LCSelfSignerDeviceBridge {
    static let shared = LCSelfSignerDeviceBridge()

    private static let defaultHost = "10.7.0.1"
    private static let defaultRPPairingPort: UInt16 = 49152
    private static let lockdownPort: UInt16 = 62078
    private static let afcChunkSize = 256 * 1024

    private let ffiQueue = DispatchQueue(
        label: "com.kdt.livecontainer.selfsigner.idevice-ffi",
        qos: .userInitiated
    )
    private let pairingQueue = DispatchQueue(
        label: "com.kdt.livecontainer.selfsigner.idevice-pairing",
        qos: .userInitiated
    )
    private let probeQueue = DispatchQueue(
        label: "com.kdt.livecontainer.selfsigner.rppairing-probe",
        qos: .utility,
        attributes: .concurrent
    )

    private var activePairingCancellation: LCPairingCancellationState?
    private var activeLocationSession: LCLocationSimulationSessionBox?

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
        cachedPort: UInt16? = nil
    ) async throws -> String {
        guard !rpPairingData.isEmpty else {
            throw LCSelfSignerError.missingPairingFile
        }
        try await LCSelfSignerWireGuardServer.ensureLoopbackReady()
        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort)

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

    func resolveRPPairingPort(
        cachedPort: UInt16?,
        host: String = "10.7.0.1"
    ) async throws -> UInt16 {
        var triedPorts = Set<UInt16>([Self.lockdownPort])

        // 1. Check cached port first.
        if let cached = cachedPort, cached > 0, !triedPorts.contains(cached) {
            triedPorts.insert(cached)
            if await probeRPPairingPortAsync(host: host, port: cached, connectTimeout: 1.5, answerTimeout: 2.0) {
                return cached
            }
        }

        // 2. Check well-known default port 49152.
        if !triedPorts.contains(Self.defaultRPPairingPort) {
            triedPorts.insert(Self.defaultRPPairingPort)
            if await probeRPPairingPortAsync(host: host, port: Self.defaultRPPairingPort, connectTimeout: 1.5, answerTimeout: 2.0) {
                return Self.defaultRPPairingPort
            }
        }

        // 3. Browse Bonjour `_remotepairing._tcp.` for advertised dynamic ports.
        let bonjourPorts = await MainActor.run {
            LCRPPairingBonjourBrowser()
        }.discoverPorts(timeout: 2.0)

        for port in bonjourPorts where !triedPorts.contains(port) {
            triedPorts.insert(port)
            if await probeRPPairingPortAsync(host: host, port: port, connectTimeout: 1.5, answerTimeout: 2.0) {
                return port
            }
        }

        // 4. Bounded parallel probe across ephemeral ports 49153...65535 (skipping 62078).
        let candidates = (49153...65535).compactMap { raw -> UInt16? in
            let p = UInt16(raw)
            return triedPorts.contains(p) ? nil : p
        }

        if let found = await scanRPPairingPorts(host: host, candidates: candidates, maxConcurrency: 32) {
            return found
        }

        throw LCSelfSignerError.tunnelFailed(
            "Unable to locate the iOS RemotePairing service on \(host). Verify Wi-Fi and Loopback VPN are active."
        )
    }

    // MARK: - Provisioning Profiles (Misagent over RSD)

    func installProvisioningProfiles(
        _ profiles: [Data],
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> (installedCount: Int, resolvedPort: UInt16) {
        guard !profiles.isEmpty else {
            let port = try await resolveRPPairingPort(cachedPort: cachedPort)
            return (0, port)
        }

        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort)
        let installedCount: Int = try await runBlockingFFI {
            defer { tunnel.close() }
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                throw LCSelfSignerError.tunnelFailed("Tunnel session closed unexpectedly.")
            }
            var clientPtr: OpaquePointer?
            try Self.checkFFI(
                misagent_connect_rsd(adapter, handshake, &clientPtr),
                context: "misagent_connect_rsd"
            )
            guard let rawClient = clientPtr else {
                throw LCSelfSignerError.tunnelFailed("Misagent client handle was null.")
            }
            let client = LCMisagentClientBox(rawClient)

            var count = 0
            for profile in profiles {
                try profile.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                    try Self.checkFFI(
                        misagent_install(client.handle, base, profile.count),
                        context: "misagent_install"
                    )
                }
                count += 1
            }
            return count
        }

        return (installedCount, tunnel.resolvedPort)
    }

    func copyInstalledProvisioningProfiles(
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> ([Data], UInt16) {
        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort)
        let profiles: [Data] = try await runBlockingFFI {
            defer { tunnel.close() }
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                throw LCSelfSignerError.tunnelFailed("Tunnel session closed unexpectedly.")
            }
            var clientPtr: OpaquePointer?
            try Self.checkFFI(
                misagent_connect_rsd(adapter, handshake, &clientPtr),
                context: "misagent_connect_rsd"
            )
            guard let rawClient = clientPtr else {
                throw LCSelfSignerError.tunnelFailed("Misagent client handle was null.")
            }
            let client = LCMisagentClientBox(rawClient)

            var rawProfiles: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?
            var rawLengths: UnsafeMutablePointer<Int>?
            var count: Int = 0
            try Self.checkFFI(
                misagent_copy_all(client.handle, &rawProfiles, &rawLengths, &count),
                context: "misagent_copy_all"
            )
            guard let rawProfiles, let rawLengths, count > 0 else {
                return []
            }
            defer { misagent_free_profiles(rawProfiles, rawLengths, count) }

            var results: [Data] = []
            results.reserveCapacity(count)
            for i in 0..<count {
                guard let ptr = rawProfiles[i], rawLengths[i] > 0 else { continue }
                results.append(Data(bytes: ptr, count: rawLengths[i]))
            }
            return results
        }
        return (profiles, tunnel.resolvedPort)
    }

    // MARK: - Sideloading (AFC + InstallationProxy over RSD)

    func sideloadIPA(
        at ipaURL: URL,
        bundleID: String,
        isUpgrade: Bool,
        rpPairingData: Data,
        cachedPort: UInt16?,
        progress: (@Sendable (Double, String) -> Void)?,
        onBeforeInstallProxyUpgrade: (@Sendable () -> Void)? = nil
    ) async throws -> UInt16 {
        let attrs = try FileManager.default.attributesOfItem(atPath: ipaURL.path)
        let totalBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard totalBytes > 0 else {
            throw LCSelfSignerError.invalidIPA("The signed IPA file at \(ipaURL.lastPathComponent) is empty.")
        }

        progress?(0.05, "Opening device tunnel…")
        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort)
        let stagingName = "LC_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10)).ipa"
        let remotePath = "/PublicStaging/\(stagingName)"

        try await runBlockingFFI {
            defer { tunnel.close() }
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                throw LCSelfSignerError.tunnelFailed("Tunnel session closed unexpectedly.")
            }

            // 1. Upload IPA in 256 KB chunks to /PublicStaging via AFC.
            progress?(0.10, "Connecting to device file transfer…")
            var afcPtr: OpaquePointer?
            try Self.checkFFI(
                afc_client_connect_rsd(adapter, handshake, &afcPtr),
                context: "afc_client_connect_rsd"
            )
            guard let rawAfc = afcPtr else {
                throw LCSelfSignerError.installationFailed("AFC client handle was null.")
            }
            let afc = LCAfcClientBox(rawAfc)

            if let mkdirErr = "/PublicStaging".withCString({ afc_make_directory(afc.handle, $0) }) {
                idevice_error_free(mkdirErr)
            }

            defer {
                if let rmErr = remotePath.withCString({ afc_remove_path(afc.handle, $0) }) {
                    idevice_error_free(rmErr)
                }
            }

            var afcFilePtr: OpaquePointer?
            try Self.checkFFI(
                remotePath.withCString { afc_file_open(afc.handle, $0, AfcWrOnly, &afcFilePtr) },
                context: "afc_file_open"
            )
            guard let rawAfcFile = afcFilePtr else {
                throw LCSelfSignerError.installationFailed("Unable to open AFC staging file.")
            }
            let afcFile = LCAfcFileBox(rawAfcFile)

            let fileHandle = try FileHandle(forReadingFrom: ipaURL)
            defer { try? fileHandle.close() }

            var uploadedBytes: Int64 = 0
            while true {
                let chunk = try fileHandle.read(upToCount: Self.afcChunkSize) ?? Data()
                if chunk.isEmpty { break }
                try chunk.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                    try Self.checkFFI(
                        afc_file_write(afcFile.handle, base, chunk.count),
                        context: "afc_file_write"
                    )
                }
                uploadedBytes += Int64(chunk.count)
                let fraction = min(1.0, Double(uploadedBytes) / Double(totalBytes))
                progress?(0.10 + fraction * 0.45, "Uploading package (\(Int(fraction * 100))%)…")
            }

            if let closeErr = afcFile.close() {
                try Self.checkFFI(closeErr, context: "afc_file_close")
            }

            // 2. Install or upgrade via InstallationProxy with PackageType = Developer.
            progress?(0.56, isUpgrade ? "Upgrading \(bundleID)…" : "Installing \(bundleID)…")
            var instPtr: OpaquePointer?
            try Self.checkFFI(
                installation_proxy_connect_rsd(adapter, handshake, &instPtr),
                context: "installation_proxy_connect_rsd"
            )
            guard let rawInst = instPtr else {
                throw LCSelfSignerError.installationFailed("InstallationProxy handle was null.")
            }
            let instClient = LCInstallationProxyClientBox(rawInst)

            guard let dict = plist_new_dict(),
                  let devString = "Developer".withCString({ plist_new_string($0) }) else {
                throw LCSelfSignerError.installationFailed("Unable to construct installation options plist.")
            }
            let optionsBox = LCPlistBox(dict)
            "PackageType".withCString { keyPtr in
                plist_dict_set_item(optionsBox.handle, keyPtr, devString)
            }

            let progressBox = LCInstallProgressBox { pct in
                let clamped = min(100, Int(pct))
                let normalized = 0.56 + (Double(clamped) / 100.0) * 0.42
                progress?(normalized, isUpgrade ? "Upgrading (\(clamped)%)…" : "Installing (\(clamped)%)…")
            }

            if isUpgrade {
                onBeforeInstallProxyUpgrade?()
            }

            try withExtendedLifetime(progressBox) {
                let ctx = Unmanaged.passUnretained(progressBox).toOpaque()
                let err = remotePath.withCString { pathPtr -> UnsafeMutablePointer<IdeviceFfiError>? in
                    if isUpgrade {
                        return installation_proxy_upgrade_with_callback(
                            instClient.handle,
                            pathPtr,
                            optionsBox.handle,
                            lcInstallProgressTrampoline,
                            ctx
                        )
                    } else {
                        return installation_proxy_install_with_callback(
                            instClient.handle,
                            pathPtr,
                            optionsBox.handle,
                            lcInstallProgressTrampoline,
                            ctx
                        )
                    }
                }
                try Self.checkFFI(
                    err,
                    context: isUpgrade ? "installation_proxy_upgrade_with_callback" : "installation_proxy_install_with_callback",
                    mapAsInstallError: true
                )
            }
        }

        progress?(1.0, "Installed successfully.")
        return tunnel.resolvedPort
    }

    func uninstallApp(
        bundleID: String,
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> UInt16 {
        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort)
        try await runBlockingFFI {
            defer { tunnel.close() }
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                throw LCSelfSignerError.tunnelFailed("Tunnel session closed unexpectedly.")
            }
            var instPtr: OpaquePointer?
            try Self.checkFFI(
                installation_proxy_connect_rsd(adapter, handshake, &instPtr),
                context: "installation_proxy_connect_rsd"
            )
            guard let rawInst = instPtr else {
                throw LCSelfSignerError.installationFailed("InstallationProxy handle was null.")
            }
            let instClient = LCInstallationProxyClientBox(rawInst)
            let progressBox = LCInstallProgressBox { _ in }

            try withExtendedLifetime(progressBox) {
                let ctx = Unmanaged.passUnretained(progressBox).toOpaque()
                let err = bundleID.withCString { bidPtr in
                    installation_proxy_uninstall_with_callback(
                        instClient.handle,
                        bidPtr,
                        nil,
                        lcInstallProgressTrampoline,
                        ctx
                    )
                }
                try Self.checkFFI(
                    err,
                    context: "installation_proxy_uninstall_with_callback",
                    mapAsInstallError: true
                )
            }
        }
        return tunnel.resolvedPort
    }

    func listInstalledUserApps(
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> ([[String: String]], UInt16) {
        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort)
        let apps: [[String: String]] = try await runBlockingFFI {
            defer { tunnel.close() }
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                throw LCSelfSignerError.tunnelFailed("Tunnel session closed unexpectedly.")
            }
            var instPtr: OpaquePointer?
            try Self.checkFFI(
                installation_proxy_connect_rsd(adapter, handshake, &instPtr),
                context: "installation_proxy_connect_rsd"
            )
            guard let rawInst = instPtr else {
                throw LCSelfSignerError.tunnelFailed("InstallationProxy handle was null.")
            }
            let instClient = LCInstallationProxyClientBox(rawInst)

            var rawResult: UnsafeMutableRawPointer?
            var count: Int = 0
            try Self.checkFFI(
                "User".withCString { installation_proxy_get_apps(instClient.handle, $0, nil, 0, &rawResult, &count) },
                context: "installation_proxy_get_apps"
            )
            guard let rawResult, count > 0 else {
                return []
            }

            let plistArray = rawResult.assumingMemoryBound(to: plist_t?.self)
            defer { idevice_plist_array_free(plistArray, UInt(count)) }

            let keys = [
                "CFBundleIdentifier",
                "CFBundleDisplayName",
                "CFBundleName",
                "CFBundleShortVersionString",
                "CFBundleVersion",
                "Path",
                "ApplicationType",
                "SignerIdentity"
            ]

            var entries: [[String: String]] = []
            entries.reserveCapacity(count)
            for i in 0..<count {
                guard let appPlist = plistArray[i] else { continue }
                var dict: [String: String] = [:]
                for key in keys {
                    if let val = Self.plistStringValue(appPlist, key: key) {
                        dict[key] = val
                    }
                }
                if !dict.isEmpty {
                    entries.append(dict)
                }
            }
            return entries
        }
        return (apps, tunnel.resolvedPort)
    }

    // MARK: - In-App RemotePairing Host (iOS 27+)

    func startInAppPairing(
        hostName: String = "LiveContainer",
        onPIN: @escaping @Sendable (String) -> Void
    ) async throws -> (rpPairingData: Data, udid: String?, deviceName: String?, deviceModel: String?) {
        cancelInAppPairing()

        let cancelState = LCPairingCancellationState()
        activePairingCancellation = cancelState

        let advertiser = await MainActor.run { LCPairableHostAdvertiser() }
        let keepAlive = await MainActor.run { LCSelfSignerAudioKeepAlive() }
        await MainActor.run { keepAlive.start() }

        defer {
            if activePairingCancellation === cancelState {
                activePairingCancellation = nil
            }
            Task { @MainActor in
                advertiser.stop()
                keepAlive.stop()
            }
        }

        // 1. Prepare host identity & Bonjour TXT payload.
        struct PreparedHost: Sendable {
            let hostBox: LCPairableHostBox
            let serviceID: String
            let txtRecords: [String: Data]
            let hostAltIRK: Data
        }

        let prepared: PreparedHost = try await runBlockingFFI(on: pairingQueue) {
            var hostPtr: OpaquePointer?
            var serviceIDPtr: UnsafeMutablePointer<CChar>?
            var txtDataPtr: UnsafeMutablePointer<UInt8>?
            var txtLen: UInt = 0
            var altIRK = [UInt8](repeating: 0, count: 16)

            let model = Self.deviceHardwareModel()
            let err = hostName.withCString { namePtr in
                model.withCString { modelPtr in
                    altIRK.withUnsafeMutableBufferPointer { irkBuf in
                        pairable_host_prepare(
                            namePtr,
                            modelPtr,
                            false,
                            &hostPtr,
                            &serviceIDPtr,
                            &txtDataPtr,
                            &txtLen,
                            irkBuf.baseAddress
                        )
                    }
                }
            }
            try Self.checkFFI(err, context: "pairable_host_prepare", mapAsPairingError: true)

            guard let rawHost = hostPtr, let rawServiceID = serviceIDPtr else {
                if let serviceIDPtr { idevice_string_free(serviceIDPtr) }
                if let txtDataPtr { idevice_data_free(txtDataPtr, txtLen) }
                throw LCSelfSignerError.pairingFailed("pairable_host_prepare returned an empty host handle.")
            }

            let hostBox = LCPairableHostBox(rawHost)
            let serviceID = String(cString: rawServiceID)
            idevice_string_free(rawServiceID)

            var txtDict: [String: Data] = [:]
            if let txtDataPtr, txtLen > 0 {
                let xmlData = Data(bytes: txtDataPtr, count: Int(txtLen))
                idevice_data_free(txtDataPtr, txtLen)
                txtDict = Self.decodeTXTPlistData(xmlData)
            }

            return PreparedHost(
                hostBox: hostBox,
                serviceID: serviceID,
                txtRecords: txtDict,
                hostAltIRK: Data(altIRK)
            )
        }

        if cancelState.isCancelled {
            throw LCSelfSignerError.pairingFailed("Pairing was cancelled.")
        }

        // 2. Bind dual-stack TCP listener and advertise via Bonjour.
        let (listenFD, listenPort) = try Self.createDualStackTCPListener()
        cancelState.setListenFD(listenFD)

        await MainActor.run {
            advertiser.publish(
                serviceID: prepared.serviceID,
                port: Int32(listenPort),
                txtRecords: prepared.txtRecords
            )
        }

        // 3. Accept incoming pairing connections from iOS Settings and run pair-setup.
        // Loop until a real pairing handshake completes, cancellation occurs, or the 180s deadline expires,
        // closing transient probe client sockets cleanly rather than aborting on the first probe.
        let result: (Data, String?, String?, String?) = try await withTaskCancellationHandler {
            try await runBlockingFFI(on: pairingQueue) {
                defer {
                    cancelState.clearListenFD()
                    Darwin.close(listenFD)
                }

                let overallDeadline = ProcessInfo.processInfo.systemUptime + 180.0
                let pinBox = LCPairingPINBox(onPIN)

                return try withExtendedLifetime(pinBox) {
                    let ctx = Unmanaged.passUnretained(pinBox).toOpaque()

                    while true {
                        if cancelState.isCancelled {
                            throw LCSelfSignerError.pairingFailed("Pairing was cancelled.")
                        }

                        let remaining = overallDeadline - ProcessInfo.processInfo.systemUptime
                        guard remaining > 0 else {
                            throw LCSelfSignerError.pairingFailed(
                                "Timed out waiting for iOS Settings to connect. Open Settings › Privacy & Security › Developer Mode and select Pair."
                            )
                        }

                        let clientFD = try Self.acceptConnectionWithCancellation(
                            listenFD: listenFD,
                            cancelState: cancelState,
                            timeout: remaining
                        )
                        cancelState.setActiveClientFD(clientFD)

                        let attemptResult: (Data, String?, String?, String?)? = {
                            defer {
                                cancelState.clearActiveClientFD()
                                Darwin.close(clientFD)
                            }

                            var peerDevicePtr: UnsafeMutablePointer<RpPairingPeerDeviceC>?
                            var pairingFilePtr: OpaquePointer?

                            let err = pairable_host_accept_fd(
                                prepared.hostBox.handle,
                                clientFD,
                                lcPairingPINTrampoline,
                                ctx,
                                &peerDevicePtr,
                                &pairingFilePtr
                            )
                            if let err {
                                idevice_error_free(err)
                                if let peerDevicePtr { rppairing_peer_device_free(peerDevicePtr) }
                                if let pairingFilePtr { rp_pairing_file_free(pairingFilePtr) }
                                return nil
                            }

                            guard let rawPairingFile = pairingFilePtr else {
                                if let peerDevicePtr { rppairing_peer_device_free(peerDevicePtr) }
                                return nil
                            }
                            let pairingFileBox = LCRpPairingFileBox(rawPairingFile)

                            var udid: String?
                            var deviceName: String?
                            var deviceModel: String?
                            if let peerDevicePtr {
                                defer { rppairing_peer_device_free(peerDevicePtr) }
                                let peer = peerDevicePtr.pointee
                                udid = peer.udid.map { String(cString: $0) }
                                deviceName = peer.name.map { String(cString: $0) }
                                deviceModel = peer.model.map { String(cString: $0) }
                            }

                            var outBytes: UnsafeMutablePointer<UInt8>?
                            var outLen: UInt = 0
                            if let serializeErr = rp_pairing_file_to_bytes(pairingFileBox.handle, &outBytes, &outLen) {
                                idevice_error_free(serializeErr)
                                return nil
                            }
                            guard let outBytes, outLen > 0 else {
                                return nil
                            }
                            defer { idevice_data_free(outBytes, outLen) }

                            let data = Data(bytes: outBytes, count: Int(outLen))
                            _ = LCSelfSignerKeychain.savePairingHostIdentity(prepared.hostAltIRK)
                            return (data, udid, deviceName, deviceModel)
                        }()

                        if let completed = attemptResult {
                            return completed
                        }

                        if cancelState.isCancelled {
                            throw LCSelfSignerError.pairingFailed("Pairing was cancelled.")
                        }
                    }
                }
            }
        } onCancel: {
            cancelState.cancel()
        }

        return result
    }

    func cancelInAppPairing() {
        activePairingCancellation?.cancel()
        activePairingCancellation = nil
    }

    // MARK: - Cryptex1 Developer Disk Image (cryptexd over RSD)

    func queryMountedDDI(
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> (mounted: Bool, version: String?, resolvedPort: UInt16) {
        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort)
        let result: (Bool, String?) = try await runBlockingFFI {
            defer { tunnel.close() }
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                throw LCSelfSignerError.ddiFailed("Tunnel session closed unexpectedly.")
            }
            var installedPtr: UnsafeMutablePointer<InstalledCryptexC>?
            try Self.checkFFI(
                cryptexd_installed_ddi(adapter, handshake, &installedPtr),
                context: "cryptexd_installed_ddi",
                mapAsDDIError: true
            )
            guard let installedPtr else {
                return (false, nil)
            }
            defer { cryptexd_free_installed_cryptex(installedPtr) }
            let version = installedPtr.pointee.version.map { String(cString: $0) }
            return (true, version)
        }
        return (result.0, result.1, tunnel.resolvedPort)
    }

    func installCryptex1DDI(
        restoreDirURL: URL,
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> (version: String?, resolvedPort: UInt16) {
        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort)
        let restorePath = restoreDirURL.path
        let version: String? = try await runBlockingFFI {
            defer { tunnel.close() }
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                throw LCSelfSignerError.ddiFailed("Tunnel session closed unexpectedly.")
            }

            var assetsPtr: OpaquePointer?
            try Self.checkFFI(
                restorePath.withCString { cryptex1_assets_load($0, &assetsPtr) },
                context: "cryptex1_assets_load",
                mapAsDDIError: true
            )
            guard let rawAssets = assetsPtr else {
                throw LCSelfSignerError.ddiFailed("Failed to load Cryptex1 Developer Disk Image assets.")
            }
            let assets = LCCryptex1AssetsBox(rawAssets)

            var installedPtr: UnsafeMutablePointer<InstalledCryptexC>?
            try Self.checkFFI(
                cryptexd_install_ddi(adapter, handshake, assets.handle, &installedPtr),
                context: "cryptexd_install_ddi",
                mapAsDDIError: true
            )
            guard let installedPtr else {
                return nil
            }
            defer { cryptexd_free_installed_cryptex(installedPtr) }
            return installedPtr.pointee.version.map { String(cString: $0) }
        }
        return (version, tunnel.resolvedPort)
    }

    // MARK: - Location Simulation (DVT RemoteServer + LocationSimulation)

    func setSimulatedLocation(
        latitude: Double,
        longitude: Double,
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> UInt16 {
        // Reuse existing live location simulation session if healthy.
        if let existing = activeLocationSession, existing.locationHandle != nil {
            do {
                try await runBlockingFFI {
                    guard let loc = existing.locationHandle else {
                        throw LCSelfSignerError.locationFailed("Location simulation handle is closed.")
                    }
                    try Self.checkFFI(
                        location_simulation_set(loc, latitude, longitude),
                        context: "location_simulation_set",
                        mapAsLocationError: true
                    )
                }
                return existing.resolvedPort
            } catch {
                // Reconnect fresh session below if existing tunnel dropped.
                let stale = activeLocationSession
                activeLocationSession = nil
                if let stale {
                    try? await runBlockingFFI { stale.close() }
                }
            }
        }

        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort)
        let session: LCLocationSimulationSessionBox = try await runBlockingFFI {
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                tunnel.close()
                throw LCSelfSignerError.locationFailed("Tunnel session closed unexpectedly.")
            }

            var serverPtr: OpaquePointer?
            do {
                try Self.checkFFI(
                    remote_server_connect_rsd(adapter, handshake, &serverPtr),
                    context: "remote_server_connect_rsd",
                    mapAsLocationError: true
                )
            } catch {
                tunnel.close()
                throw error
            }
            guard let rawServer = serverPtr else {
                tunnel.close()
                throw LCSelfSignerError.locationFailed("DVT RemoteServer handle was null.")
            }
            let serverBox = LCRemoteServerBox(rawServer)

            var locPtr: OpaquePointer?
            do {
                try Self.checkFFI(
                    location_simulation_new(serverBox.handle, &locPtr),
                    context: "location_simulation_new",
                    mapAsLocationError: true
                )
            } catch {
                tunnel.close()
                throw error
            }
            guard let rawLoc = locPtr else {
                tunnel.close()
                throw LCSelfSignerError.locationFailed("LocationSimulation handle was null.")
            }

            let sessionBox = LCLocationSimulationSessionBox(
                locationHandle: rawLoc,
                remoteServerBox: serverBox,
                tunnelBox: tunnel
            )

            do {
                try Self.checkFFI(
                    location_simulation_set(sessionBox.locationHandle, latitude, longitude),
                    context: "location_simulation_set",
                    mapAsLocationError: true
                )
            } catch {
                sessionBox.close()
                throw error
            }
            return sessionBox
        }

        activeLocationSession = session
        return session.resolvedPort
    }

    func clearSimulatedLocation() async throws {
        guard let session = activeLocationSession else { return }
        activeLocationSession = nil
        try await runBlockingFFI {
            defer { session.close() }
            guard let loc = session.locationHandle else { return }
            try Self.checkFFI(
                location_simulation_clear(loc),
                context: "location_simulation_clear",
                mapAsLocationError: true
            )
        }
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

    private func openTunnel(
        rpPairingData: Data,
        cachedPort: UInt16?,
        host: String = defaultHost
    ) async throws -> LCTunnelSessionBox {
        let port = try await resolveRPPairingPort(cachedPort: cachedPort, host: host)
        let hostLabel = deterministicHostLabel(for: rpPairingData)

        do {
            return try await dialRPPairingTunnel(
                rpPairingData: rpPairingData,
                host: host,
                port: port,
                hostLabel: hostLabel
            )
        } catch {
            // If a cached port just rotated, resolve fresh without cache and retry once.
            guard cachedPort != nil else { throw error }
            let freshPort = try await resolveRPPairingPort(cachedPort: nil, host: host)
            return try await dialRPPairingTunnel(
                rpPairingData: rpPairingData,
                host: host,
                port: freshPort,
                hostLabel: hostLabel
            )
        }
    }

    private func dialRPPairingTunnel(
        rpPairingData: Data,
        host: String,
        port: UInt16,
        hostLabel: String
    ) async throws -> LCTunnelSessionBox {
        try await runBlockingFFI {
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
            try Self.checkFFI(err, context: "tunnel_create_rppairing")

            guard let rawAdapter = adapterPtr, let rawHandshake = handshakePtr else {
                if let handshakePtr { rsd_handshake_free(handshakePtr) }
                if let adapterPtr { adapter_free(adapterPtr) }
                throw LCSelfSignerError.tunnelFailed("Tunnel creation succeeded without adapter/handshake handles.")
            }
            return LCTunnelSessionBox(adapter: rawAdapter, handshake: rawHandshake, resolvedPort: port)
        }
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

    private func runBlockingFFI<T: Sendable>(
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
                        connectTimeout: 0.35,
                        answerTimeout: 0.65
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

    // MARK: - Dual-Stack TCP Listener for In-App Pairing

    private static func createDualStackTCPListener() throws -> (fd: Int32, port: UInt16) {
        // Prefer dual-stack AF_INET6 with IPV6_V6ONLY = 0 so both IPv4 & IPv6 connections work.
        let fd6 = Darwin.socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        if fd6 >= 0 {
            var reuse: Int32 = 1
            var v6Only: Int32 = 0
            _ = Darwin.setsockopt(fd6, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            _ = Darwin.setsockopt(fd6, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))

            var addr6 = sockaddr_in6()
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_addr = in6addr_any
            addr6.sin6_port = 0

            let bound = withUnsafePointer(to: &addr6) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd6, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            if bound == 0 && Darwin.listen(fd6, 8) == 0 {
                var actual = sockaddr_in6()
                var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
                let named = withUnsafeMutablePointer(to: &actual) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.getsockname(fd6, $0, &len)
                    }
                }
                if named == 0 {
                    let port = UInt16(bigEndian: actual.sin6_port)
                    if port != 0 {
                        return (fd6, port)
                    }
                }
            }
            Darwin.close(fd6)
        }

        // Fallback to IPv4 listener.
        let fd4 = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd4 >= 0 else {
            throw LCSelfSignerError.pairingFailed("Failed to create pairing listener socket (errno \(errno)).")
        }
        var reuse: Int32 = 1
        _ = Darwin.setsockopt(fd4, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr4 = sockaddr_in()
        addr4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr4.sin_family = sa_family_t(AF_INET)
        addr4.sin_addr.s_addr = INADDR_ANY.bigEndian
        addr4.sin_port = 0

        let bound = withUnsafePointer(to: &addr4) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd4, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd4, 8) == 0 else {
            let err = errno
            Darwin.close(fd4)
            throw LCSelfSignerError.pairingFailed("Failed to bind pairing listener (errno \(err)).")
        }

        var actual4 = sockaddr_in()
        var len4 = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named4 = withUnsafeMutablePointer(to: &actual4) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd4, $0, &len4)
            }
        }
        guard named4 == 0 else {
            Darwin.close(fd4)
            throw LCSelfSignerError.pairingFailed("Unable to determine pairing listener port.")
        }
        return (fd4, UInt16(bigEndian: actual4.sin_port))
    }

    private static func acceptConnectionWithCancellation(
        listenFD: Int32,
        cancelState: LCPairingCancellationState,
        timeout: TimeInterval
    ) throws -> Int32 {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if cancelState.isCancelled {
                throw LCSelfSignerError.pairingFailed("Pairing was cancelled.")
            }
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 200)
            if rc < 0 {
                if errno == EINTR { continue }
                if cancelState.isCancelled {
                    throw LCSelfSignerError.pairingFailed("Pairing was cancelled.")
                }
                throw LCSelfSignerError.pairingFailed("Pairing listener poll error (errno \(errno)).")
            }
            if rc == 0 { continue }

            if (pfd.revents & Int16(POLLIN)) != 0 {
                var peer = sockaddr_storage()
                var peerLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let clientFD = withUnsafeMutablePointer(to: &peer) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(listenFD, $0, &peerLen)
                    }
                }
                if clientFD >= 0 {
                    return clientFD
                }
            }
        }
        throw LCSelfSignerError.pairingFailed(
            "Timed out waiting for iOS Settings to connect. Open Settings › Privacy & Security › Developer Mode and select Pair."
        )
    }

    // MARK: - Helpers (Error Mapping, Plist & Pairing Parsing)

    private static func checkFFI(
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

    private static func plistStringValue(_ node: plist_t, key: String) -> String? {
        guard let item = key.withCString({ plist_dict_get_item(node, $0) }) else {
            return nil
        }
        var rawStr: UnsafeMutablePointer<CChar>?
        plist_get_string_val(item, &rawStr)
        guard let rawStr else { return nil }
        defer { plist_mem_free(rawStr) }
        return String(cString: rawStr)
    }

    private static func decodeTXTPlistData(_ data: Data) -> [String: Data] {
        guard let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = obj as? [String: Any] else {
            return [:]
        }
        var out: [String: Data] = [:]
        for (key, value) in dict {
            if let str = value as? String {
                out[key] = Data(str.utf8)
            } else if let raw = value as? Data {
                out[key] = raw
            } else if let num = value as? NSNumber {
                out[key] = Data(num.stringValue.utf8)
            }
        }
        return out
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

    private static func deviceHardwareModel() -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        let bytes = withUnsafeBytes(of: &sysinfo.machine) { raw -> [UInt8] in
            var out: [UInt8] = []
            for byte in raw {
                if byte == 0 { break }
                out.append(byte)
            }
            return out
        }
        let model = String(decoding: bytes, as: UTF8.self)
        return model.isEmpty ? "iPhone" : model
    }
}
