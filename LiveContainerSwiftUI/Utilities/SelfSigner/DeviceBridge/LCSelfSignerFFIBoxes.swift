//
//  LCSelfSignerFFIBoxes.swift
//  LiveContainerSwiftUI
//
//  RAII handle boxes over IDevice C FFI pointers, non-capturing C callback
//  trampolines, and thread-safe pairing cancellation state.
//

import Darwin
import Foundation
import IDevice

// MARK: - RAII Handle Boxes

internal final class LCRpPairingFileBox: @unchecked Sendable {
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

internal final class LCMisagentClientBox: @unchecked Sendable {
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

internal final class LCLockdowndClientBox: @unchecked Sendable {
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

internal final class LCAfcClientBox: @unchecked Sendable {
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

internal final class LCAfcFileBox: @unchecked Sendable {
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

internal final class LCInstallationProxyClientBox: @unchecked Sendable {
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

internal final class LCPairableHostBox: @unchecked Sendable {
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

internal final class LCCryptex1AssetsBox: @unchecked Sendable {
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

internal final class LCRemoteServerBox: @unchecked Sendable {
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
internal final class LCLocationSimulationSessionBox: @unchecked Sendable {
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

internal final class LCPlistBox: @unchecked Sendable {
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

internal final class LCInstallProgressBox: @unchecked Sendable {
    let handler: @Sendable (UInt64) -> Void

    init(_ handler: @escaping @Sendable (UInt64) -> Void) {
        self.handler = handler
    }
}

internal let lcInstallProgressTrampoline: @convention(c) (UInt64, UnsafeMutableRawPointer?) -> Void = { progress, context in
    guard let context else { return }
    let box = Unmanaged<LCInstallProgressBox>.fromOpaque(context).takeUnretainedValue()
    box.handler(progress)
}

internal final class LCPairingPINBox: @unchecked Sendable {
    let handler: @Sendable (String) -> Void

    init(_ handler: @escaping @Sendable (String) -> Void) {
        self.handler = handler
    }
}

internal let lcPairingPINTrampoline: @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void = { pinPtr, context in
    guard let pinPtr, let context else { return }
    let box = Unmanaged<LCPairingPINBox>.fromOpaque(context).takeUnretainedValue()
    box.handler(String(cString: pinPtr))
}

// MARK: - Pairing Cancellation & Advertising State

/// The bridge is an actor, but Cancel on the pairing screen has to shut the
/// socket down immediately from the main actor. This box is the reference both
/// sides share; the state it holds locks itself.
internal final class LCPairingCancellationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var state: LCPairingCancellationState?

    func set(_ state: LCPairingCancellationState?) {
        lock.lock()
        self.state = state
        lock.unlock()
    }

    func clear(_ state: LCPairingCancellationState) {
        lock.lock()
        if self.state === state { self.state = nil }
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let state = self.state
        self.state = nil
        lock.unlock()
        state?.cancel()
    }
}

internal final class LCPairingCancellationState: @unchecked Sendable {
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
