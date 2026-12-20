//
//  LCBuiltInJITScriptEngine.swift
//  LiveContainerSwiftUI
//
//  Native TXM / brk #0xf00d JIT debugger engine implementing the Resources/universal.js
//  protocol with 128-packet pipelined `$M<addr>,1:69#<cksum>` page preparation over
//  `debug_proxy_send_raw`, plus optional JavaScriptCore execution for custom scripts.
//

import Darwin
import Foundation
import JavaScriptCore

// MARK: - JIT Protocol Mode

enum LCBuiltInJITMode: String, Sendable {
    case standardDetach = "CS_DEBUGGED (Detach)"
    case txmUniversal = "TXM Universal (brk #0xf00d)"
    case customScript = "Custom JIT Script"

    var staysAttached: Bool {
        self != .standardDetach
    }
}

enum LCBuiltInJITSessionOutcome: Sendable {
    case detached(preparedBytes: UInt64)
    case processExited(code: Int32, preparedBytes: UInt64)
    case processSignaled(signal: Int32, preparedBytes: UInt64)
    case cancelled(preparedBytes: UInt64)
}

// MARK: - GDB Remote Serial Protocol Helpers

enum LCGDBRemote {
    static let pcRegisterNumber = 32
    static let pageSize: UInt64 = 16_384
    static let pipelineBatchSize = 128
    static let maxPreparableRegionBytes: UInt64 = 4 * 1024 * 1024 * 1024 // 4 GiB safety cap

    @inline(__always)
    static func hexByte(_ byte: UInt8) -> String {
        let s = String(byte, radix: 16)
        return s.count == 1 ? "0" + s : s
    }

    @inline(__always)
    static func checksum(_ payload: String) -> String {
        var sum: UInt8 = 0
        for b in payload.utf8 {
            sum &+= b
        }
        return hexByte(sum)
    }

    @inline(__always)
    static func framePacket(_ payload: String) -> String {
        "$\(payload)#\(checksum(payload))"
    }

    /// Formats a single `$M<hex>,1:69#<cksum>` page-touch packet used for TXM JIT page preparation.
    @inline(__always)
    static func pageTouchPacket(at address: UInt64) -> String {
        framePacket("M\(String(address, radix: 16)),1:69")
    }

    /// Encodes a 64-bit register value into 16 little-endian hex characters (8 bytes).
    static func littleEndianHex64(_ value: UInt64) -> String {
        var out = ""
        out.reserveCapacity(16)
        for shift in stride(from: 0, to: 64, by: 8) {
            out += hexByte(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
        return out
    }

    /// Decodes little-endian hex bytes (up to 8 bytes / 16 hex chars) into a `UInt64`.
    static func parseLittleEndianHex<S: StringProtocol>(_ hex: S) -> UInt64? {
        let bytes = Array(hex.utf8)
        guard !bytes.isEmpty, bytes.count % 2 == 0, bytes.count <= 16 else {
            return nil
        }
        var value: UInt64 = 0
        for idx in stride(from: 0, to: bytes.count, by: 2) {
            guard let hi = hexNibble(bytes[idx]), let lo = hexNibble(bytes[idx + 1]) else {
                return nil
            }
            let byteVal = UInt64((hi << 4) | lo)
            value |= byteVal << UInt64((idx / 2) * 8)
        }
        return value
    }

    /// Decodes a hex-encoded memory reply into a UTF-8 / ASCII string, stopping at NUL if present.
    static func decodeHexASCII(_ hex: String) -> String {
        let utf8 = Array(hex.utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(utf8.count / 2)
        var i = 0
        while i + 1 < utf8.count {
            guard let hi = hexNibble(utf8[i]), let lo = hexNibble(utf8[i + 1]) else {
                break
            }
            let byte = (hi << 4) | lo
            if byte == 0 {
                break
            }
            bytes.append(byte)
            i += 2
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Extracts the 16-bit immediate from an AArch64 `brk #imm16` instruction, or `nil` if not a `brk`.
    static func extractBrkImmediate(from instruction: UInt32) -> UInt16? {
        guard (instruction & 0xFFE0_001F) == 0xD420_0000 else {
            return nil
        }
        return UInt16((instruction >> 5) & 0xFFFF)
    }

    static func pageCount(for size: UInt64) -> Int {
        guard size > 0 else { return 0 }
        return Int((size - 1) / pageSize + 1)
    }

    @inline(__always)
    private static func hexNibble(_ ascii: UInt8) -> UInt8? {
        switch ascii {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return ascii - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return ascii - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return ascii - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}

// MARK: - GDB Stop Reply Parser

struct LCGDBStopReply: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        case signal(UInt8)
        case exited(UInt8)
        case killed(UInt8)
    }

    let reason: Reason
    let threadID: String?
    let registers: [Int: UInt64]

    init?(_ reply: String) {
        guard let kind = reply.first else { return nil }
        let codeStr = reply.dropFirst().prefix(2)
        guard codeStr.count == 2, let code = UInt8(codeStr, radix: 16) else { return nil }

        switch kind {
        case "W":
            self.reason = .exited(code)
            self.threadID = nil
            self.registers = [:]
            return
        case "X":
            self.reason = .killed(code)
            self.threadID = nil
            self.registers = [:]
            return
        case "S":
            self.reason = .signal(code)
            self.threadID = nil
            self.registers = [:]
            return
        case "T":
            self.reason = .signal(code)
        default:
            return nil
        }

        var foundThread: String?
        var parsedRegs: [Int: UInt64] = [:]

        let body = reply.dropFirst(3)
        for token in body.split(separator: ";") {
            guard let colonIdx = token.firstIndex(of: ":") else { continue }
            let key = token[..<colonIdx]
            let val = token[token.index(after: colonIdx)...]
            if key == "thread" {
                foundThread = String(val)
            } else if let regNum = Int(key, radix: 16),
                      let regVal = LCGDBRemote.parseLittleEndianHex(val) {
                parsedRegs[regNum] = regVal
            }
        }

        self.threadID = foundThread
        self.registers = parsedRegs
    }
}

// MARK: - Thread-Safe Cancellation Flag

final class LCJITStopToken: @unchecked Sendable {
    private let lock = NSLock()
    private var _stopped = false

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _stopped
    }

    func stop() {
        lock.lock()
        _stopped = true
        lock.unlock()
    }
}

// MARK: - Built-In JIT Script & TXM Engine

enum LCBuiltInJITScriptEngine {

    /// Resolves whether a TXM `brk #0xf00d` handler is needed for this device.
    static var isTXMRequired: Bool {
        if LCUtils.isTXMScriptRequired() {
            return true
        }
        // Fallback hardware heuristic for iOS 26/27 TXM chips when IOKit node is hidden in sandboxed contexts.
        let majorOS = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        guard majorOS >= 26 else { return false }
        let machine = hardwareMachineIdentifier()
        let family = machine.prefix { $0.isLetter }
        let parts = machine.dropFirst(family.count).split(separator: ",").compactMap { Int($0) }
        guard parts.count == 2 else { return majorOS >= 27 }
        if majorOS >= 27 {
            // A12Z (iPad8,9..12) lacks TXM; newer chips require TXM page preparation.
            return !(family == "iPad" && parts[0] == 8 && (9...12).contains(parts[1]))
        }
        return (family == "iPhone" || family == "iPad") && parts[0] >= 14
    }

    /// Resolves the appropriate JIT mode given an optional base64/raw script override.
    static func resolveMode(customScript: String?) -> (mode: LCBuiltInJITMode, decodedCustomJS: String?) {
        if let raw = customScript?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let decoded = decodeScriptIfBase64(raw)
            // If the script matches the bundled universal.js (or its base64), run the faster native TXM loop.
            if isBundledUniversalScript(rawInput: raw, decodedText: decoded) {
                return (isTXMRequired ? .txmUniversal : .standardDetach, nil)
            }
            return (.customScript, decoded)
        }
        return (isTXMRequired ? .txmUniversal : .standardDetach, nil)
    }

    // MARK: - Attach & Serve (Blocking; Run on Dedicated JIT DispatchQueue)

    /// Attaches `debugserver` to `pid` and drives either CS_DEBUGGED detach, native TXM `brk #0xf00d`
    /// loop, or a custom JavaScriptCore script.
    static func attachAndServe(
        pid: Int,
        session: LCBuiltInDebugProxySession,
        mode: LCBuiltInJITMode,
        customJS: String?,
        stopToken: LCJITStopToken,
        onAttached: (@Sendable () -> Void)? = nil,
        onPreparedRegion: (@Sendable (UInt64) -> Void)? = nil,
        log: @escaping @Sendable (String) -> Void
    ) throws -> LCBuiltInJITSessionOutcome {
        guard pid > 0 else {
            throw LCBuiltInJITError.invalidPID(pid)
        }
        guard pid != Int(getpid()) else {
            throw LCBuiltInJITError.selfAttachBlocked(
                "Self-attach to LiveContainer's own PID (\(pid)) is forbidden because attaching debugserver to the calling process deadlocks XNU."
            )
        }

        // 1. Switch debugserver into no-ack mode before attaching.
        session.enableNoAckMode(log: log)

        // 2. If running a custom JS script, let the script drive vAttach/continue or pre-attach cleanly.
        if mode == .customScript, let jsSource = customJS, !jsSource.isEmpty {
            onAttached?()
            return try runCustomJavaScript(
                pid: pid,
                scriptSource: jsSource,
                session: session,
                stopToken: stopToken,
                onPreparedRegion: onPreparedRegion,
                log: log
            )
        }

        // 3. Attach via vAttach;<pid_hex> (with one brief retry if target is still initializing).
        try attachToPID(pid: pid, session: session, log: log)
        onAttached?()

        // 4. Non-TXM devices only need CS_DEBUGGED set by attach; detach immediately.
        if mode == .standardDetach {
            let detachReply = (try? session.sendCommand("D")) ?? ""
            log("CS_DEBUGGED set on PID \(pid); detached (\(detachReply.isEmpty ? "ok" : detachReply)).")
            return .detached(preparedBytes: 0)
        }

        // 5. TXM Universal (`brk #0xf00d`) event loop matching Resources/universal.js.
        return try runNativeTXMUniversalLoop(
            pid: pid,
            session: session,
            stopToken: stopToken,
            onPreparedRegion: onPreparedRegion,
            log: log
        )
    }

    // MARK: - 128-Packet Pipelined Memory Region Preparation

    /// Prepares every 16 KB page in `[address, address + size)` by pipelining up to 128
    /// `$M<hex>,1:69#<cksum>` packets per `debug_proxy_send_raw` write and draining replies in order.
    @discardableResult
    static func prepareMemoryRegion(
        address: UInt64,
        size: UInt64,
        session: LCBuiltInDebugProxySession,
        stopToken: LCJITStopToken? = nil,
        log: (@Sendable (String) -> Void)? = nil
    ) throws -> (pagesPrepared: Int, refused: Int) {
        guard size > 0 else {
            return (0, 0)
        }
        guard size <= LCGDBRemote.maxPreparableRegionBytes, address <= UInt64.max - size else {
            log?("Skipped out-of-range JIT region request (addr=0x\(String(address, radix: 16)), size=\(size)).")
            return (0, 0)
        }

        let totalPages = LCGDBRemote.pageCount(for: size)
        var prepared = 0
        var refused = 0
        var pageIndex = 0

        while pageIndex < totalPages {
            if stopToken?.isStopped == true || session.closed {
                throw LCBuiltInJITError.sessionClosed
            }
            let batchCount = min(LCGDBRemote.pipelineBatchSize, totalPages - pageIndex)
            var payload = ""
            payload.reserveCapacity(batchCount * 22)
            for offset in 0..<batchCount {
                let pageAddr = address &+ UInt64(pageIndex + offset) &* LCGDBRemote.pageSize
                payload += LCGDBRemote.pageTouchPacket(at: pageAddr)
            }

            try session.sendRaw(Array(payload.utf8))

            for _ in 0..<batchCount {
                let reply = try session.readResponse()
                if reply == "OK" {
                    prepared += 1
                } else {
                    refused += 1
                }
            }

            pageIndex += batchCount
        }

        let formattedSize = ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .memory)
        let refusedSuffix = refused > 0 ? ", \(refused) refused" : ""
        log?("Prepared \(formattedSize) at 0x\(String(address, radix: 16)) (\(totalPages) pages\(refusedSuffix)).")
        return (prepared, refused)
    }

    // MARK: - vAttach & Stop Reply Helpers

    private static func attachToPID(
        pid: Int,
        session: LCBuiltInDebugProxySession,
        log: @escaping @Sendable (String) -> Void
    ) throws {
        let cmd = "vAttach;\(String(pid, radix: 16))"
        for attempt in 1...2 {
            var reply = try session.sendCommand(cmd)
            while reply.hasPrefix("O"), reply != "OK" {
                reply = try session.readResponse()
            }

            if let stop = LCGDBStopReply(reply) {
                switch stop.reason {
                case .signal:
                    log("Attached to PID \(pid) (\(reply.prefix(32))).")
                    return
                case .exited(let status):
                    throw LCBuiltInJITError.attachFailed("Target PID \(pid) exited with status \(status) during attach.")
                case .killed(let sig):
                    throw LCBuiltInJITError.attachFailed("Target PID \(pid) terminated by signal \(sig) during attach.")
                }
            }

            if reply.isEmpty || reply.hasPrefix("E") {
                log("vAttach;\(String(pid, radix: 16)) attempt \(attempt) replied '\(reply.isEmpty ? "empty" : reply)'.")
                if attempt == 1 {
                    Thread.sleep(forTimeInterval: 0.4)
                    continue
                }
                throw LCBuiltInJITError.attachFailed("debugserver replied '\(reply.isEmpty ? "empty" : reply)'.")
            }

            // Accept non-error responses just like universal.js.
            log("Attached to PID \(pid) (reply: \(reply.prefix(40))).")
            return
        }
    }

    private static func continueAndAwaitStop(
        command: String,
        session: LCBuiltInDebugProxySession
    ) throws -> String {
        var reply = try session.sendCommand(command)
        while reply.hasPrefix("O"), reply != "OK" {
            reply = try session.readResponse()
        }
        return reply
    }

    private static func readRegister(
        _ regNum: Int,
        stop: LCGDBStopReply,
        threadID: String,
        session: LCBuiltInDebugProxySession
    ) throws -> UInt64? {
        if let cached = stop.registers[regNum] {
            return cached
        }
        let reply = try session.sendCommand("p\(String(regNum, radix: 16));thread:\(threadID);")
        return LCGDBRemote.parseLittleEndianHex(reply)
    }

    private static func writeRegister(
        _ regNum: Int,
        value: UInt64,
        threadID: String,
        session: LCBuiltInDebugProxySession,
        log: @escaping @Sendable (String) -> Void
    ) throws {
        let hexVal = LCGDBRemote.littleEndianHex64(value)
        let reply = try session.sendCommand("P\(String(regNum, radix: 16))=\(hexVal);thread:\(threadID);")
        if reply != "OK" {
            log("Warning: failed to write register \(regNum) (reply: '\(reply)').")
        }
    }

    // MARK: - Native TXM Universal Loop (Resources/universal.js Protocol)

    private static func runNativeTXMUniversalLoop(
        pid: Int,
        session: LCBuiltInDebugProxySession,
        stopToken: LCJITStopToken,
        onPreparedRegion: (@Sendable (UInt64) -> Void)?,
        log: @escaping @Sendable (String) -> Void
    ) throws -> LCBuiltInJITSessionOutcome {
        var totalPreparedBytes: UInt64 = 0
        var unreadableCount = 0
        var nextCommand = "c"

        while !stopToken.isStopped && !session.closed {
            let rawStop = try continueAndAwaitStop(command: nextCommand, session: session)
            nextCommand = "c"

            if stopToken.isStopped {
                session.sendDetachPacket()
                return .cancelled(preparedBytes: totalPreparedBytes)
            }

            guard let stop = LCGDBStopReply(rawStop) else {
                unreadableCount += 1
                if unreadableCount >= 5 {
                    throw LCBuiltInJITError.attachFailed("Unexpected debugserver reply: '\(rawStop.prefix(48))'")
                }
                log("Ignoring non-stop debugserver packet '\(rawStop.prefix(32))'; continuing.")
                continue
            }
            unreadableCount = 0

            switch stop.reason {
            case .exited(let code):
                log("Target PID \(pid) exited (status \(code)).")
                return .processExited(code: Int32(code), preparedBytes: totalPreparedBytes)

            case .killed(let sig):
                log("Target PID \(pid) ended on signal \(sig).")
                return .processSignaled(signal: Int32(sig), preparedBytes: totalPreparedBytes)

            case .signal(let sig):
                guard let tid = stop.threadID else {
                    continue
                }
                guard let pc = try readRegister(LCGDBRemote.pcRegisterNumber, stop: stop, threadID: tid, session: session) else {
                    log("Missing PC register on signal 0x\(LCGDBRemote.hexByte(sig)); continuing.")
                    continue
                }

                // Read the 4-byte AArch64 instruction at PC to check for `brk #imm`.
                let insnHex = try session.sendCommand("m\(String(pc, radix: 16)),4")
                let insnVal = LCGDBRemote.parseLittleEndianHex(insnHex).map { UInt32(truncatingIfNeeded: $0) }
                guard let insn = insnVal, let brkImm = LCGDBRemote.extractBrkImmediate(from: insn) else {
                    // Forward non-breakpoint signals to the guest process (except SIGINT/SIGSTOP/0).
                    if sig != 0 && sig != UInt8(SIGINT) && sig != UInt8(SIGSTOP) {
                        nextCommand = "vCont;S\(LCGDBRemote.hexByte(sig)):\(tid)"
                    }
                    continue
                }

                switch brkImm {
                case 0xf00d:
                    // Advance PC past `brk #0xf00d`.
                    try writeRegister(LCGDBRemote.pcRegisterNumber, value: pc &+ 4, threadID: tid, session: session, log: log)
                    let x16 = try readRegister(16, stop: stop, threadID: tid, session: session) ?? .max

                    switch x16 {
                    case 0: // CMD_DETACH
                        let reply = (try? session.sendCommand("D")) ?? ""
                        log("Universal CMD_DETACH (x16=0) received; detached (\(reply.isEmpty ? "ok" : reply)).")
                        return .detached(preparedBytes: totalPreparedBytes)

                    case 1: // CMD_PREPARE_REGION
                        let x0 = try readRegister(0, stop: stop, threadID: tid, session: session) ?? 0
                        let x1 = try readRegister(1, stop: stop, threadID: tid, session: session) ?? 0
                        if x0 == 0 && x1 == 0 {
                            continue
                        }
                        var regionAddr = x0
                        if regionAddr == 0 {
                            let allocReply = try session.sendCommand("_M\(String(x1, radix: 16)),rx")
                            guard !allocReply.isEmpty,
                                  !allocReply.hasPrefix("E"),
                                  let allocated = UInt64(allocReply, radix: 16),
                                  allocated != 0 else {
                                log("Failed to allocate RX region of \(x1) bytes (reply: '\(allocReply)').")
                                continue
                            }
                            regionAddr = allocated
                            log("Allocated RX JIT region at 0x\(String(regionAddr, radix: 16)) (\(x1) bytes).")
                        }

                        _ = try prepareMemoryRegion(
                            address: regionAddr,
                            size: x1,
                            session: session,
                            stopToken: stopToken,
                            log: log
                        )
                        totalPreparedBytes &+= x1
                        onPreparedRegion?(x1)
                        try writeRegister(0, value: regionAddr, threadID: tid, session: session, log: log)

                    case 2: // CMD_NEW_BREAKPOINTS
                        let x0 = try readRegister(0, stop: stop, threadID: tid, session: session) ?? 0
                        let x1 = try readRegister(1, stop: stop, threadID: tid, session: session) ?? 0
                        if x0 != 0 && x1 > 0 && x1 <= 262_144 {
                            let scriptHex = try session.sendCommand("m\(String(x0, radix: 16)),\(String(x1, radix: 16))")
                            let scriptPreview = LCGDBRemote.decodeHexASCII(scriptHex).prefix(80)
                            log("Guest sent dynamic breakpoint script via x16=2 (\(x1) bytes): \(scriptPreview)")
                        } else {
                            log("Guest invoked x16=2 (CMD_NEW_BREAKPOINTS); skipped empty payload.")
                        }

                    default:
                        log("Unknown universal brk #0xf00d command x16=0x\(String(x16, radix: 16)); continuing.")
                    }

                case 0x69:
                    // Matches universal.js: advance PC and return 0xE0000069 in x0 so apps migrate to universal calls.
                    try writeRegister(LCGDBRemote.pcRegisterNumber, value: pc &+ 4, threadID: tid, session: session, log: log)
                    try writeRegister(0, value: 0xE000_0069, threadID: tid, session: session, log: log)
                    log("Legacy brk #0x69 handled per universal protocol (returned 0xE0000069).")

                case 0x68:
                    try writeRegister(LCGDBRemote.pcRegisterNumber, value: pc &+ 4, threadID: tid, session: session, log: log)
                    log("Legacy brk #0x68 skipped by native universal handler.")

                default:
                    if sig != 0 && sig != UInt8(SIGINT) && sig != UInt8(SIGSTOP) {
                        nextCommand = "vCont;S\(LCGDBRemote.hexByte(sig)):\(tid)"
                    }
                }
            }
        }

        session.sendDetachPacket()
        return .cancelled(preparedBytes: totalPreparedBytes)
    }

    // MARK: - Optional JavaScriptCore Host Runner (Custom Per-App Scripts)

    private static func runCustomJavaScript(
        pid: Int,
        scriptSource: String,
        session: LCBuiltInDebugProxySession,
        stopToken: LCJITStopToken,
        onPreparedRegion: (@Sendable (UInt64) -> Void)?,
        log: @escaping @Sendable (String) -> Void
    ) throws -> LCBuiltInJITSessionOutcome {
        guard let vm = JSVirtualMachine(), let context = JSContext(virtualMachine: vm) else {
            throw LCBuiltInJITError.attachFailed("Failed to initialize JavaScriptCore context.")
        }

        let totalPrepared = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
        totalPrepared.initialize(to: 0)
        defer {
            totalPrepared.deinitialize(count: 1)
            totalPrepared.deallocate()
        }

        var jsExceptionMessage: String?
        context.exceptionHandler = { _, exception in
            jsExceptionMessage = exception?.toString() ?? "Unknown JavaScript exception"
            log("JS error: \(jsExceptionMessage ?? "")")
        }

        let getPidBlock: @convention(block) () -> Int = {
            pid
        }
        context.setObject(getPidBlock, forKeyedSubscript: "get_pid" as NSString)

        let logBlock: @convention(block) (String) -> Void = { message in
            log("[JS] \(message)")
        }
        context.setObject(logBlock, forKeyedSubscript: "log" as NSString)

        let sendCommandBlock: @convention(block) (String) -> String = { cmd in
            if stopToken.isStopped || session.closed {
                return ""
            }
            do {
                return try session.sendCommand(cmd)
            } catch {
                log("[JS] send_command(\(cmd.prefix(24))) failed: \(error.localizedDescription)")
                return ""
            }
        }
        context.setObject(sendCommandBlock, forKeyedSubscript: "send_command" as NSString)

        let prepareRegionBlock: @convention(block) (JSValue, JSValue) -> String = { addrVal, sizeVal in
            if stopToken.isStopped || session.closed {
                return "ERR_CLOSED"
            }
            guard let addr = Self.parseJSUInt64(addrVal), let size = Self.parseJSUInt64(sizeVal) else {
                log("[JS] prepare_memory_region received invalid arguments.")
                return "ERR_ARGS"
            }
            do {
                let result = try Self.prepareMemoryRegion(
                    address: addr,
                    size: size,
                    session: session,
                    stopToken: stopToken,
                    log: log
                )
                totalPrepared.pointee &+= size
                onPreparedRegion?(size)
                return "OK:\(result.pagesPrepared)"
            } catch {
                log("[JS] prepare_memory_region failed: \(error.localizedDescription)")
                return "ERR:\(error.localizedDescription)"
            }
        }
        context.setObject(prepareRegionBlock, forKeyedSubscript: "prepare_memory_region" as NSString)

        log("Evaluating custom JIT script (\(scriptSource.count) chars) for PID \(pid)…")
        _ = context.evaluateScript(scriptSource)

        if let err = jsExceptionMessage {
            throw LCBuiltInJITError.attachFailed("Custom JIT script failed: \(err)")
        }
        if stopToken.isStopped {
            return .cancelled(preparedBytes: totalPrepared.pointee)
        }
        return .detached(preparedBytes: totalPrepared.pointee)
    }

    // MARK: - Helpers

    private static func parseJSUInt64(_ value: JSValue) -> UInt64? {
        if let str = value.toString()?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty {
            if str.hasPrefix("0x") || str.hasPrefix("0X") {
                return UInt64(str.dropFirst(2), radix: 16)
            }
            if let dec = UInt64(str, radix: 10) {
                return dec
            }
        }
        let num = value.toDouble()
        if num.isFinite && num >= 0 {
            return UInt64(num)
        }
        return nil
    }

    private static func decodeScriptIfBase64(_ input: String) -> String {
        let compact = input.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "")
        if let data = Data(base64Encoded: compact),
           let decoded = String(data: data, encoding: .utf8),
           !decoded.isEmpty {
            return decoded
        }
        return input
    }

    private static func isBundledUniversalScript(rawInput: String, decodedText: String) -> Bool {
        if let bundledBase64 = LCUtils.base64EncodedUniversalJITScript(),
           !bundledBase64.isEmpty,
           rawInput == bundledBase64 {
            return true
        }
        // Also match if the decoded text is the bundled Universal JIT Script header.
        return decodedText.contains("const CMD_PREPARE_REGION = 1;")
            && decodedText.contains("JIT26HandleBrk0xf00d")
    }

    private static func hardwareMachineIdentifier() -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        let bytes = withUnsafeBytes(of: &sysinfo.machine) { raw -> [UInt8] in
            var out: [UInt8] = []
            for b in raw {
                if b == 0 { break }
                out.append(b)
            }
            return out
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
