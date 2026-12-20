//
//  LCBuiltInJITBridge.swift
//  LiveContainerSwiftUI
//
//  Low-level Swift 6 FFI wrappers over the bundled IDevice.xcframework
//  (debug_proxy, process_control, app_service, heartbeat) reusing
//  LCSelfSignerDeviceBridge's RemotePairing + RSD tunnel.
//

import Darwin
import Foundation
import IDevice

// MARK: - Built-In JIT Errors & Records

enum LCBuiltInJITError: LocalizedError, Sendable {
    case missingPairingRecord
    case selfAttachBlocked(String)
    case appNotDebuggable(bundleID: String)
    case invalidPID(Int)
    case ffiError(context: String, message: String)
    case launchFailed(String)
    case attachFailed(String)
    case sessionClosed

    var errorDescription: String? {
        switch self {
        case .missingPairingRecord:
            return "No RemotePairing record found. Pair this device in Self-Signer (Settings › Pairing & Loopback) before using Built-In JIT."
        case .selfAttachBlocked(let reason):
            return reason
        case .appNotDebuggable(let bundleID):
            return "Cannot attach JIT to \(bundleID): this app is not signed for debugging (missing get-task-allow). App Store and system apps cannot be launched with JIT — only developer-signed / sideloaded apps or LiveContainer guest apps are supported."
        case .invalidPID(let pid):
            return "Invalid target PID (\(pid))."
        case .ffiError(let context, let message):
            return "\(context): \(message)"
        case .launchFailed(let message):
            return "Failed to launch target app for JIT: \(message)"
        case .attachFailed(let message):
            return "Debugserver failed to attach: \(message)"
        case .sessionClosed:
            return "Built-In JIT debug session is closed."
        }
    }
}

struct LCBuiltInJITAppEntry: Identifiable, Hashable, Sendable {
    var id: String { bundleID }
    let bundleID: String
    let displayName: String
    let version: String
    let isSystemApp: Bool
    let isDeveloperApp: Bool
    let path: String?
}

struct LCBuiltInJITProcessToken: Hashable, Sendable {
    let pid: Int
    let executableURL: String
}

// MARK: - RAII Handle Boxes

private final class LCJITDebugProxyBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    func close() {
        if let current = handle {
            handle = nil
            debug_proxy_free(current)
        }
    }

    deinit {
        close()
    }
}

private final class LCJITRemoteServerBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    func close() {
        if let current = handle {
            handle = nil
            remote_server_free(current)
        }
    }

    deinit {
        close()
    }
}

private final class LCJITProcessControlBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    func close() {
        if let current = handle {
            handle = nil
            process_control_free(current)
        }
    }

    deinit {
        close()
    }
}

private final class LCJITAppServiceBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    func close() {
        if let current = handle {
            handle = nil
            app_service_free(current)
        }
    }

    deinit {
        close()
    }
}

private final class LCJITHeartbeatBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    func close() {
        if let current = handle {
            handle = nil
            heartbeat_client_free(current)
        }
    }

    deinit {
        close()
    }
}

private final class LCJITSpringBoardBox: @unchecked Sendable {
    var handle: OpaquePointer?

    init(_ handle: OpaquePointer) {
        self.handle = handle
    }

    func close() {
        if let current = handle {
            handle = nil
            springboard_services_free(current)
        }
    }

    deinit {
        close()
    }
}

// MARK: - Active Debug Proxy Session

/// Owns a long-lived `DebugProxyHandle` (plus optional `ProcessControlHandle`, `RemoteServerHandle`,
/// and `HeartbeatClientHandle`) bound to an RPPairing `LCTunnelSessionBox`.
/// Frees handles in strict reverse dependency order on `close()` / `deinit`.
final class LCBuiltInDebugProxySession: @unchecked Sendable {
    let resolvedPort: UInt16

    private let stateLock = NSLock()
    private var isClosed = false
    private var debugProxyBox: LCJITDebugProxyBox?
    private var processControlBox: LCJITProcessControlBox?
    private var remoteServerBox: LCJITRemoteServerBox?
    private var heartbeatBox: LCJITHeartbeatBox?
    private var tunnelBox: LCTunnelSessionBox?

    init(
        tunnelBox: LCTunnelSessionBox,
        debugProxy: OpaquePointer,
        processControl: OpaquePointer?,
        remoteServer: OpaquePointer?,
        heartbeat: OpaquePointer?
    ) {
        self.resolvedPort = tunnelBox.resolvedPort
        self.tunnelBox = tunnelBox
        self.debugProxyBox = LCJITDebugProxyBox(debugProxy)
        self.processControlBox = processControl.map(LCJITProcessControlBox.init)
        self.remoteServerBox = remoteServer.map(LCJITRemoteServerBox.init)
        self.heartbeatBox = heartbeat.map(LCJITHeartbeatBox.init)
    }

    deinit {
        close()
    }

    var closed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isClosed
    }

    var hasHeartbeat: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return !isClosed && heartbeatBox?.handle != nil
    }

    private func currentDebugProxy() throws -> OpaquePointer {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !isClosed, let handle = debugProxyBox?.handle else {
            throw LCBuiltInJITError.sessionClosed
        }
        return handle
    }

    private func currentProcessControl() throws -> OpaquePointer {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !isClosed, let handle = processControlBox?.handle else {
            throw LCBuiltInJITError.sessionClosed
        }
        return handle
    }

    private func currentHeartbeat() throws -> OpaquePointer {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !isClosed, let handle = heartbeatBox?.handle else {
            throw LCBuiltInJITError.sessionClosed
        }
        return handle
    }

    // MARK: - Debugserver Operations (Blocking; Call on Dedicated JIT Queue)

    func sendCommand(_ commandString: String) throws -> String {
        let proxy = try currentDebugProxy()
        guard let cmdPtr = commandString.withCString({ debugserver_command_new($0, nil, 0) }) else {
            throw LCBuiltInJITError.ffiError(
                context: "debugserver_command_new",
                message: "Unable to allocate command '\(commandString.prefix(32))'."
            )
        }
        defer { debugserver_command_free(cmdPtr) }

        var responsePtr: UnsafeMutablePointer<CChar>?
        let err = debug_proxy_send_command(proxy, cmdPtr, &responsePtr)
        defer {
            if let responsePtr {
                idevice_string_free(responsePtr)
            }
        }
        try LCBuiltInJITBridge.checkFFI(err, context: "debug_proxy_send_command(\(commandString.prefix(24)))")
        return responsePtr.map { String(cString: $0) } ?? ""
    }

    func readResponse() throws -> String {
        let proxy = try currentDebugProxy()
        var responsePtr: UnsafeMutablePointer<CChar>?
        let err = debug_proxy_read_response(proxy, &responsePtr)
        defer {
            if let responsePtr {
                idevice_string_free(responsePtr)
            }
        }
        try LCBuiltInJITBridge.checkFFI(err, context: "debug_proxy_read_response")
        return responsePtr.map { String(cString: $0) } ?? ""
    }

    func sendRaw(_ bytes: [UInt8]) throws {
        guard !bytes.isEmpty else { return }
        let proxy = try currentDebugProxy()
        try bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            let err = debug_proxy_send_raw(proxy, base, UInt(buf.count))
            try LCBuiltInJITBridge.checkFFI(err, context: "debug_proxy_send_raw")
        }
    }

    func readRaw(maxLength: Int) throws -> String {
        guard maxLength > 0 else { return "" }
        let proxy = try currentDebugProxy()
        var responsePtr: UnsafeMutablePointer<CChar>?
        let err = debug_proxy_read(proxy, UInt(maxLength), &responsePtr)
        defer {
            if let responsePtr {
                idevice_string_free(responsePtr)
            }
        }
        try LCBuiltInJITBridge.checkFFI(err, context: "debug_proxy_read")
        return responsePtr.map { String(cString: $0) } ?? ""
    }

    func sendAck() throws {
        let proxy = try currentDebugProxy()
        try LCBuiltInJITBridge.checkFFI(debug_proxy_send_ack(proxy), context: "debug_proxy_send_ack")
    }

    func sendNack() throws {
        let proxy = try currentDebugProxy()
        try LCBuiltInJITBridge.checkFFI(debug_proxy_send_nack(proxy), context: "debug_proxy_send_nack")
    }

    func setAckMode(_ enabled: Bool) throws {
        let proxy = try currentDebugProxy()
        debug_proxy_set_ack_mode(proxy, enabled ? 1 : 0)
    }

    /// Disables GDB RSP acknowledgements on both debugserver and local IDevice proxy.
    func enableNoAckMode(log: (@Sendable (String) -> Void)? = nil) {
        do {
            try sendAck()
            try sendAck()
            let reply = try sendCommand("QStartNoAckMode")
            if reply != "OK" {
                log?("QStartNoAckMode replied '\(reply)' (continuing)")
            }
        } catch {
            log?("QStartNoAckMode warning: \(error.localizedDescription)")
        }
        try? setAckMode(false)
    }

    /// Best-effort graceful detach (`D`) before tearing down sockets.
    func sendDetachPacket() {
        _ = try? sendCommand("D")
    }

    // MARK: - Process Control Operations

    func launchAppSuspended(
        bundleID: String,
        killExisting: Bool = true
    ) throws -> Int {
        let pc = try currentProcessControl()
        var pidOut: UInt64 = 0
        let err = bundleID.withCString { bidPtr in
            process_control_launch_app(
                pc,
                bidPtr,
                nil,
                0,
                nil,
                0,
                true,
                killExisting,
                &pidOut
            )
        }
        do {
            try LCBuiltInJITBridge.checkFFI(err, context: "process_control_launch_app")
        } catch let jitError as LCBuiltInJITError {
            if case .ffiError(_, let message) = jitError {
                let lower = message.lowercased()
                if lower.contains("expected integer pid")
                    || lower.contains("get-task-allow")
                    || lower.contains("not debuggable")
                    || lower.contains("denied") {
                    throw LCBuiltInJITError.appNotDebuggable(bundleID: bundleID)
                }
                if lower.contains("notfound") || lower.contains("not found") {
                    throw LCBuiltInJITError.launchFailed(
                        "App '\(bundleID)' is not installed on this device. Verify the bundle identifier and try again."
                    )
                }
            }
            throw jitError
        }
        guard pidOut > 0, pidOut <= UInt64(Int.max) else {
            throw LCBuiltInJITError.launchFailed("Device returned invalid PID \(pidOut) for \(bundleID).")
        }
        // Best-effort memory limit removal for JIT emulators/runtimes.
        if let memErr = process_control_disable_memory_limit(pc, pidOut) {
            idevice_error_free(memErr)
        }
        return Int(pidOut)
    }

    func killApp(pid: Int) throws {
        guard pid > 0 else { return }
        let pc = try currentProcessControl()
        try LCBuiltInJITBridge.checkFFI(
            process_control_kill_app(pc, UInt64(pid)),
            context: "process_control_kill_app"
        )
    }

    // MARK: - Heartbeat Tick

    /// Waits for a `marco` heartbeat from `lockdownd` over RSD and replies `polo`.
    func heartbeatStep(intervalSeconds: UInt64 = 15) throws -> UInt64 {
        let hb = try currentHeartbeat()
        var nextInterval: UInt64 = intervalSeconds
        try LCBuiltInJITBridge.checkFFI(
            heartbeat_get_marco(hb, intervalSeconds, &nextInterval),
            context: "heartbeat_get_marco"
        )
        try LCBuiltInJITBridge.checkFFI(
            heartbeat_send_polo(hb),
            context: "heartbeat_send_polo"
        )
        return max(1, nextInterval)
    }

    // MARK: - Teardown

    func close() {
        stateLock.lock()
        if isClosed {
            stateLock.unlock()
            return
        }
        isClosed = true
        let proxy = debugProxyBox
        let pc = processControlBox
        let rs = remoteServerBox
        let hb = heartbeatBox
        let tunnel = tunnelBox
        debugProxyBox = nil
        processControlBox = nil
        remoteServerBox = nil
        heartbeatBox = nil
        tunnelBox = nil
        stateLock.unlock()

        // Strictly release child service handles before parent RemoteServer and RSD tunnel.
        proxy?.close()
        pc?.close()
        rs?.close()
        hb?.close()
        tunnel?.close()
    }
}

// MARK: - Built-In JIT Bridge

enum LCBuiltInJITBridge {
    private static let ffiQueue = DispatchQueue(
        label: "com.kdt.livecontainer.builtin-jit.ffi",
        qos: .userInitiated,
        attributes: .concurrent
    )

    // MARK: - App Enumeration (AppService with InstallationProxy Fallback)

    static func listInstalledApps(
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> (apps: [LCBuiltInJITAppEntry], resolvedPort: UInt16) {
        guard !rpPairingData.isEmpty else {
            throw LCBuiltInJITError.missingPairingRecord
        }

        do {
            let result = try await LCSelfSignerDeviceBridge.shared.withRPPairingTunnel(
                rpPairingData: rpPairingData,
                cachedPort: cachedPort
            ) { adapter, handshake, _ -> [LCBuiltInJITAppEntry] in
                var servicePtr: OpaquePointer?
                try Self.checkFFI(
                    app_service_connect_rsd(adapter, handshake, &servicePtr),
                    context: "app_service_connect_rsd"
                )
                guard let rawService = servicePtr else {
                    throw LCBuiltInJITError.ffiError(
                        context: "app_service_connect_rsd",
                        message: "AppService handle was null."
                    )
                }
                let appService = LCJITAppServiceBox(rawService)
                defer { appService.close() }

                var rawApps: UnsafeMutablePointer<AppListEntryC>?
                var count: UInt = 0
                try Self.checkFFI(
                    app_service_list_apps(
                        appService.handle,
                        0, // app_clips
                        1, // removable_apps
                        0, // hidden_apps
                        0, // internal_apps
                        1, // default_apps
                        &rawApps,
                        &count
                    ),
                    context: "app_service_list_apps"
                )
                guard let rawApps, count > 0 else {
                    return []
                }
                defer { app_service_free_app_list(rawApps, count) }

                var entries: [LCBuiltInJITAppEntry] = []
                entries.reserveCapacity(Int(count))
                var seen = Set<String>()

                for idx in 0..<Int(count) {
                    let item = rawApps[idx]
                    guard let bidPtr = item.bundle_identifier else { continue }
                    let bundleID = String(cString: bidPtr).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !bundleID.isEmpty, seen.insert(bundleID).inserted else { continue }

                    let displayName = item.name.map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    let version = item.version.map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
                        ?? item.bundle_version.map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
                        ?? ""
                    let path = item.path.map { String(cString: $0) }
                    let isSystem = item.is_first_party != 0 || item.is_internal != 0

                    entries.append(
                        LCBuiltInJITAppEntry(
                            bundleID: bundleID,
                            displayName: (displayName?.isEmpty == false) ? displayName! : bundleID,
                            version: version.isEmpty ? "—" : version,
                            isSystemApp: isSystem,
                            isDeveloperApp: item.is_developer_app != 0,
                            path: path
                        )
                    )
                }

                return Self.sortedAppEntries(entries)
            }
            return (result.value, result.resolvedPort)
        } catch {
            // Fallback to InstallationProxy user app listing if AppService is unavailable on this OS/DDI state.
            let (rawList, resolvedPort) = try await LCSelfSignerDeviceBridge.shared.listInstalledUserApps(
                rpPairingData: rpPairingData,
                cachedPort: cachedPort
            )
            var entries: [LCBuiltInJITAppEntry] = []
            entries.reserveCapacity(rawList.count)
            var seen = Set<String>()
            for dict in rawList {
                guard let bundleID = dict["CFBundleIdentifier"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !bundleID.isEmpty,
                      seen.insert(bundleID).inserted else {
                    continue
                }
                let displayName = dict["CFBundleDisplayName"]
                    ?? dict["CFBundleName"]
                    ?? bundleID
                let version = dict["CFBundleShortVersionString"]
                    ?? dict["CFBundleVersion"]
                    ?? "—"
                let isSystem = (dict["ApplicationType"]?.caseInsensitiveCompare("System") == .orderedSame)
                let isDev = (dict["GetTaskAllow"] == "1")
                    || (dict["SignerIdentity"]?.localizedCaseInsensitiveContains("Development") == true)
                entries.append(
                    LCBuiltInJITAppEntry(
                        bundleID: bundleID,
                        displayName: displayName,
                        version: version,
                        isSystemApp: isSystem,
                        isDeveloperApp: isDev,
                        path: dict["Path"]
                    )
                )
            }
            return (Self.sortedAppEntries(entries), resolvedPort)
        }
    }

    private static func sortedAppEntries(_ entries: [LCBuiltInJITAppEntry]) -> [LCBuiltInJITAppEntry] {
        entries.sorted { lhs, rhs in
            if lhs.isDeveloperApp != rhs.isDeveloperApp {
                return lhs.isDeveloperApp
            }
            if lhs.isSystemApp != rhs.isSystemApp {
                return !lhs.isSystemApp
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    // MARK: - Batched SpringBoard App Icons (SpringBoardServices over RSD)

    static func fetchAppIconsPNG(
        bundleIDs: [String],
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async -> (icons: [String: Data], resolvedPort: UInt16) {
        guard !rpPairingData.isEmpty else {
            return ([:], cachedPort ?? 0)
        }

        // Preserve caller priority order while deduplicating bundle identifiers.
        var orderedBundleIDs: [String] = []
        orderedBundleIDs.reserveCapacity(bundleIDs.count)
        var seen = Set<String>()
        for rawID in bundleIDs {
            let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            orderedBundleIDs.append(trimmed)
        }
        guard !orderedBundleIDs.isEmpty else {
            return ([:], cachedPort ?? 0)
        }

        let targetIDs = orderedBundleIDs
        do {
            let result = try await LCSelfSignerDeviceBridge.shared.withRPPairingTunnel(
                rpPairingData: rpPairingData,
                cachedPort: cachedPort
            ) { adapter, handshake, _ -> [String: Data] in
                var sbPtr: OpaquePointer?
                if let connectErr = springboard_services_connect_rsd(adapter, handshake, &sbPtr) {
                    idevice_error_free(connectErr)
                    return [:]
                }
                guard let rawSB = sbPtr else {
                    return [:]
                }
                let sbClient = LCJITSpringBoardBox(rawSB)
                defer { sbClient.close() }

                var icons: [String: Data] = [:]
                icons.reserveCapacity(targetIDs.count)

                for bundleID in targetIDs {
                    var rawData: UnsafeMutableRawPointer?
                    var rawLen: Int = 0
                    let err = bundleID.withCString { bidPtr in
                        springboard_services_get_icon(sbClient.handle, bidPtr, &rawData, &rawLen)
                    }
                    if let err {
                        idevice_error_free(err)
                        continue
                    }
                    if let rawData {
                        let bytes = rawData.assumingMemoryBound(to: UInt8.self)
                        defer { idevice_data_free(bytes, UInt(rawLen)) }
                        if rawLen > 0 {
                            icons[bundleID] = Data(bytes: bytes, count: rawLen)
                        }
                    }
                }
                return icons
            }
            return (result.value, result.resolvedPort)
        } catch {
            return ([:], cachedPort ?? 0)
        }
    }

    // MARK: - Running Process Inspection (AppService)

    static func listRunningProcesses(
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> (processes: [LCBuiltInJITProcessToken], resolvedPort: UInt16) {
        guard !rpPairingData.isEmpty else {
            throw LCBuiltInJITError.missingPairingRecord
        }
        let result = try await LCSelfSignerDeviceBridge.shared.withRPPairingTunnel(
            rpPairingData: rpPairingData,
            cachedPort: cachedPort
        ) { adapter, handshake, _ -> [LCBuiltInJITProcessToken] in
            var servicePtr: OpaquePointer?
            try Self.checkFFI(
                app_service_connect_rsd(adapter, handshake, &servicePtr),
                context: "app_service_connect_rsd"
            )
            guard let rawService = servicePtr else {
                throw LCBuiltInJITError.ffiError(context: "app_service_connect_rsd", message: "AppService handle was null.")
            }
            let appService = LCJITAppServiceBox(rawService)
            defer { appService.close() }

            var rawProcs: UnsafeMutablePointer<ProcessTokenC>?
            var count: UInt = 0
            try Self.checkFFI(
                app_service_list_processes(appService.handle, &rawProcs, &count),
                context: "app_service_list_processes"
            )
            guard let rawProcs, count > 0 else {
                return []
            }
            defer { app_service_free_process_list(rawProcs, count) }

            var out: [LCBuiltInJITProcessToken] = []
            out.reserveCapacity(Int(count))
            for i in 0..<Int(count) {
                let p = rawProcs[i]
                let exec = p.executable_url.map { String(cString: $0) } ?? ""
                out.append(LCBuiltInJITProcessToken(pid: Int(p.pid), executableURL: exec))
            }
            return out
        }
        return (result.value, result.resolvedPort)
    }

    // MARK: - Open Persistent Debug Proxy Session

    /// Opens an RPPairing tunnel and connects `debug_proxy` (+ optional `process_control` + optional `heartbeat`).
    static func openDebugSession(
        rpPairingData: Data,
        cachedPort: UInt16?,
        includeProcessControl: Bool,
        includeHeartbeat: Bool
    ) async throws -> LCBuiltInDebugProxySession {
        guard !rpPairingData.isEmpty else {
            throw LCBuiltInJITError.missingPairingRecord
        }

        let tunnel = try await LCSelfSignerDeviceBridge.shared.openRPPairingTunnel(
            rpPairingData: rpPairingData,
            cachedPort: cachedPort
        )

        return try await withCheckedThrowingContinuation { continuation in
            ffiQueue.async {
                do {
                    guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                        tunnel.close()
                        throw LCBuiltInJITError.sessionClosed
                    }

                    var proxyPtr: OpaquePointer?
                    do {
                        try Self.checkFFI(
                            debug_proxy_connect_rsd(adapter, handshake, &proxyPtr),
                            context: "debug_proxy_connect_rsd"
                        )
                    } catch {
                        tunnel.close()
                        throw error
                    }
                    guard let rawProxy = proxyPtr else {
                        tunnel.close()
                        throw LCBuiltInJITError.ffiError(
                            context: "debug_proxy_connect_rsd",
                            message: "DebugProxy handle was null."
                        )
                    }

                    var remoteServerPtr: OpaquePointer?
                    var processControlPtr: OpaquePointer?
                    if includeProcessControl {
                        do {
                            try Self.checkFFI(
                                remote_server_connect_rsd(adapter, handshake, &remoteServerPtr),
                                context: "remote_server_connect_rsd"
                            )
                            guard let rawServer = remoteServerPtr else {
                                throw LCBuiltInJITError.ffiError(
                                    context: "remote_server_connect_rsd",
                                    message: "RemoteServer handle was null."
                                )
                            }
                            try Self.checkFFI(
                                process_control_new(rawServer, &processControlPtr),
                                context: "process_control_new"
                            )
                            guard processControlPtr != nil else {
                                throw LCBuiltInJITError.ffiError(
                                    context: "process_control_new",
                                    message: "ProcessControl handle was null."
                                )
                            }
                        } catch {
                            if let pc = processControlPtr { process_control_free(pc) }
                            if let rs = remoteServerPtr { remote_server_free(rs) }
                            debug_proxy_free(rawProxy)
                            tunnel.close()
                            throw error
                        }
                    }

                    // Heartbeat over RSD is best-effort; if unavailable on a particular tunnel, proceed without it.
                    var heartbeatPtr: OpaquePointer?
                    if includeHeartbeat {
                        if let hbErr = heartbeat_connect_rsd(adapter, handshake, &heartbeatPtr) {
                            idevice_error_free(hbErr)
                            heartbeatPtr = nil
                        }
                    }

                    let session = LCBuiltInDebugProxySession(
                        tunnelBox: tunnel,
                        debugProxy: rawProxy,
                        processControl: processControlPtr,
                        remoteServer: remoteServerPtr,
                        heartbeat: heartbeatPtr
                    )
                    continuation.resume(returning: session)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - FFI Error Mapping

    static func checkFFI(
        _ errorPtr: UnsafeMutablePointer<IdeviceFfiError>?,
        context: String
    ) throws {
        guard let errorPtr else { return }
        defer { idevice_error_free(errorPtr) }

        let code = errorPtr.pointee.code
        let subCode = errorPtr.pointee.sub_code
        let rawMessage = errorPtr.pointee.message.map { String(cString: $0) } ?? "code \(code)/\(subCode)"
        let clean = LCSelfSignerKeychain.scrubSensitiveTokens(rawMessage)
        throw LCBuiltInJITError.ffiError(context: context, message: clean)
    }
}
