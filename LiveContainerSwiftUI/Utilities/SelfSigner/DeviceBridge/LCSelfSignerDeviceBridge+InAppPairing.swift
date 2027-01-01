//
//  LCSelfSignerDeviceBridge+InAppPairing.swift
//  LiveContainerSwiftUI
//
//  In-app RemotePairing host advertising, dual-stack TCP listener,
//  and pair-setup handshake orchestration for iOS 27+.
//

import Darwin
import Foundation
import IDevice

extension LCSelfSignerDeviceBridge {

    // MARK: - In-App RemotePairing Host (iOS 27+)

    /// iOS Settings › Privacy & Security › Developer Mode expects a Mac-class
    /// hardware identifier (`Mac17,7`) in the `_remotepairing-pairable-host._tcp`
    /// TXT record; advertising an `iPhone*` model causes iOS to hide the host.
    private static let pairableHostModel = "Mac17,7"

    func startInAppPairing(
        hostName: String = "LiveContainer",
        temporaryPeer: Bool = false,
        onStatus: (@Sendable (String) -> Void)? = nil,
        onPIN: @escaping @Sendable (String) -> Void
    ) async throws -> (rpPairingData: Data, udid: String?, deviceName: String?, deviceModel: String?, peerAddress: String?, connectionFD: Int32) {
        cancelInAppPairing()

        let cancelState = LCPairingCancellationState()
        activePairingCancellation.set(cancelState)

        // 0. Request & verify Local Network authorization BEFORE advertising Bonjour.
        onStatus?("Requesting Local Network permission…")
        let authorizer = await MainActor.run { LCLocalNetworkAuthorizer() }
        let localNetworkGranted = await withTaskCancellationHandler {
            await authorizer.request()
        } onCancel: {
            cancelState.cancel()
            Task { @MainActor in
                authorizer.cancel()
            }
        }
        guard !cancelState.isCancelled else {
            throw LCSelfSignerError.pairingFailed("Pairing was cancelled.")
        }
        guard localNetworkGranted else {
            throw LCSelfSignerError.pairingFailed(
                "Local Network permission is off. Enable it in Settings › LiveContainer › Local Network, then try again."
            )
        }

        let advertiser = await MainActor.run { LCPairableHostAdvertiser() }
        let keepAlive = await MainActor.run { LCSelfSignerAudioKeepAlive() }
        await MainActor.run { keepAlive.start() }

        defer {
            activePairingCancellation.clear(cancelState)
            Task { @MainActor in
                advertiser.stop()
                keepAlive.stop()
            }
        }

        // 1. Prepare host identity & Bonjour TXT payload using Mac17,7 host model.
        onStatus?("Preparing pairing host…")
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

            let model = Self.pairableHostModel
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

        // 2. Bind TCP listener on 0.0.0.0 and confirm Bonjour publication.
        let (listenFD, listenPort) = try Self.createPairingTCPListener()
        cancelState.setListenFD(listenFD)

        onStatus?("Advertising LiveContainer over Bonjour…")
        do {
            try await advertiser.publishAndConfirm(
                serviceID: prepared.serviceID,
                port: Int32(listenPort),
                txtRecords: prepared.txtRecords
            )
        } catch {
            cancelState.clearListenFD()
            Darwin.close(listenFD)
            throw error
        }

        onStatus?("Visible in Settings › Privacy & Security › Developer Mode")

        // 3. Accept incoming pairing connections from iOS Settings and run pair-setup.
        // Loop until a real pairing handshake completes, cancellation occurs, or the 180s deadline expires,
        // closing transient probe client sockets cleanly rather than aborting on the first probe.
        let result: (Data, String?, String?, String?, String?, Int32) = try await withTaskCancellationHandler {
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

                        let address = temporaryPeer ? Self.peerIPv4(clientFD) : nil
                        let attemptResult: (Data, String?, String?, String?, String?, Int32?)? = {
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
                                // A probe or a rejected attempt owns nothing, so the
                                // socket is closed here. A successful one is not.
                                cancelState.clearActiveClientFD()
                                Darwin.close(clientFD)
                                return nil
                            }

                            guard let rawPairingFile = pairingFilePtr else {
                                if let peerDevicePtr { rppairing_peer_device_free(peerDevicePtr) }
                                cancelState.clearActiveClientFD()
                                Darwin.close(clientFD)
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
                                cancelState.clearActiveClientFD()
                                Darwin.close(clientFD)
                                return nil
                            }
                            guard let outBytes, outLen > 0 else {
                                cancelState.clearActiveClientFD()
                                Darwin.close(clientFD)
                                return nil
                            }
                            defer { idevice_data_free(outBytes, outLen) }

                            let data = Data(bytes: outBytes, count: Int(outLen))
                            if !temporaryPeer { _ = LCSelfSignerKeychain.savePairingHostIdentity(prepared.hostAltIRK) }
                            // pairable_host_accept_fd duplicates the fd, so this one
                            // is still ours. SideInstaller keeps the connection up
                            // until the pairing file is saved; iOS commits the host
                            // to Settings while it is open and drops it if we hang
                            // up first. The caller closes it after saving.
                            return (data, udid, deviceName, deviceModel, address, clientFD)
                        }()

                        if let completed = attemptResult, let kept = completed.5 {
                            return (completed.0, completed.1, completed.2, completed.3, completed.4, kept)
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

        return (result.0, result.1, result.2, result.3, result.4, result.5)
    }

    /// Closes the pairing connection kept open so iOS Settings could commit the
    /// host. Safe to call with -1.
    nonisolated func closePairingConnection(_ fd: Int32) {
        guard fd >= 0 else { return }
        Darwin.close(fd)
    }

    // nonisolated: stop() runs synchronously on the main actor and must shut
    // the pairing socket down now. The box guards the reference with its own lock.
    nonisolated func cancelInAppPairing() {
        activePairingCancellation.cancel()
    }

    // MARK: - IPv4-First TCP Listener for In-App Pairing

    private static func createPairingTCPListener() throws -> (fd: Int32, port: UInt16) {
        // Bind IPv4 0.0.0.0 first so NetService's local Wi-Fi resolution and
        // tokio::net::TcpStream::from_std inside pairable_host_accept_fd match cleanly.
        let fd4 = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        if fd4 >= 0 {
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
            if bound == 0 && Darwin.listen(fd4, 8) == 0 {
                var actual4 = sockaddr_in()
                var len4 = socklen_t(MemoryLayout<sockaddr_in>.size)
                let named4 = withUnsafeMutablePointer(to: &actual4) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.getsockname(fd4, $0, &len4)
                    }
                }
                if named4 == 0 {
                    let port = UInt16(bigEndian: actual4.sin_port)
                    if port != 0 {
                        return (fd4, port)
                    }
                }
            }
            Darwin.close(fd4)
        }

        // Fallback to dual-stack AF_INET6 if IPv4 bind failed.
        let fd6 = Darwin.socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        guard fd6 >= 0 else {
            throw LCSelfSignerError.pairingFailed("Failed to create pairing listener socket (errno \(errno)).")
        }
        var reuse: Int32 = 1
        var v6Only: Int32 = 0
        _ = Darwin.setsockopt(fd6, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd6, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))

        var addr6 = sockaddr_in6()
        addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr6.sin6_family = sa_family_t(AF_INET6)
        addr6.sin6_addr = in6addr_any
        addr6.sin6_port = 0

        let bound6 = withUnsafePointer(to: &addr6) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd6, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bound6 == 0, Darwin.listen(fd6, 8) == 0 else {
            let err = errno
            Darwin.close(fd6)
            throw LCSelfSignerError.pairingFailed("Failed to bind pairing listener (errno \(err)).")
        }

        var actual6 = sockaddr_in6()
        var len6 = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let named6 = withUnsafeMutablePointer(to: &actual6) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd6, $0, &len6)
            }
        }
        guard named6 == 0 else {
            Darwin.close(fd6)
            throw LCSelfSignerError.pairingFailed("Unable to determine pairing listener port.")
        }
        return (fd6, UInt16(bigEndian: actual6.sin6_port))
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

    // MARK: - Pairing TXT Record Helper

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
}
