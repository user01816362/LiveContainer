//  LCSystemFairPlayRangeDecryptor.swift
//  LiveContainerSwiftUI
//
//  Swift boundary for one validated encrypted Mach-O range. Reports per-mode
//  diagnostics without exposing credentials or account identifiers.

import Foundation
#if canImport(LCSystemFairPlayCore)
import LCSystemFairPlayCore
#endif

final class LCSystemFairPlayCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func isCancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

final class LCSystemFairPlayDiagnosticCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    func text() -> String { lock.lock(); defer { lock.unlock() }; return lines.joined(separator: "\n") }
}

private final class LCSystemFairPlayPollContext: @unchecked Sendable {
    let cancellation: LCSystemFairPlayCancellation
    let progress: @Sendable (Double) -> Void

    init(cancellation: LCSystemFairPlayCancellation, progress: @escaping @Sendable (Double) -> Void) {
        self.cancellation = cancellation
        self.progress = progress
    }
}

private func lcSystemFairPlayPoll(
    _ rawContext: UnsafeMutableRawPointer?,
    _ pagesRead: UInt64,
    _ pagesTotal: UInt64
) -> Bool {
    guard let rawContext else { return false }
    let context = Unmanaged<LCSystemFairPlayPollContext>.fromOpaque(rawContext).takeUnretainedValue()
    if pagesTotal > 0 {
        context.progress(Double(pagesRead) / Double(pagesTotal))
    }
    return context.cancellation.isCancelled()
}

private func lcModeName(_ mode: Int32) -> String {
    // Order matches LCStoreFairPlayMode in LCSystemFairPlayCore.h.
    switch mode {
    case 0: "cid2"
    case 1: "cid2+sigs"
    case 2: "cid1+exec"
    case 3: "cid1+exec+sigs"
    default: "mode\(mode)"
    }
}

private func lcAttempt(at index: Int, in stats: LCStoreFairPlayRangeStats) -> LCStoreFairPlayAttempt {
    withUnsafePointer(to: stats.attempts) { pointer in
        pointer.withMemoryRebound(
            to: LCStoreFairPlayAttempt.self,
            capacity: Int(LC_STORE_FAIRPLAY_MAX_ATTEMPTS)
        ) { $0[index] }
    }
}

enum LCSystemFairPlayRangeDecryptor {
    static func decrypt(
        sourceURL: URL,
        scratchURL: URL,
        slice: LCFairPlaySlice,
        cancellation: LCSystemFairPlayCancellation,
        collector: LCSystemFairPlayDiagnosticCollector,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let fileOffset = UInt64(slice.base + slice.offset)
        let cryptIDOffset = Int64(slice.cryptID - slice.base)
        guard slice.base >= 0, slice.offset >= 0, slice.size > 0, slice.length > 0,
              slice.cryptID >= slice.base, slice.cryptID < slice.base + slice.length,
              fileOffset <= UInt64(Int64.max), slice.size <= Int.max,
              cryptIDOffset >= 0 else {
            throw LCFairPlayError.invalidEncryptionRange
        }
        let context = LCSystemFairPlayPollContext(cancellation: cancellation, progress: onProgress)
        let contextPointer = Unmanaged.passUnretained(context).toOpaque()
        let (status, stats) = await withTaskCancellationHandler {
            withExtendedLifetime(context) {
                var stats = LCStoreFairPlayRangeStats()
                let status = sourceURL.path.withCString { sourcePath in
                    scratchURL.path.withCString { scratchPath in
                        LCStoreFairPlayDecryptRange(
                            sourcePath,
                            scratchPath,
                            UInt64(slice.base),
                            UInt64(slice.length),
                            UInt64(slice.offset),
                            UInt64(slice.size),
                            cryptIDOffset,
                            slice.cpu,
                            slice.subtype,
                            lcSystemFairPlayPoll,
                            contextPointer,
                            &stats
                        )
                    }
                }
                return (status, stats)
            }
        } onCancel: {
            cancellation.cancel()
        }

        let entry = "entry=\(stats.rawSyscall ? "raw syscall 489" : "dyld symbol") " +
            "attempts=\(stats.attemptCount) accepted=\(stats.acceptedMode >= 0 ? lcModeName(stats.acceptedMode) : "none") " +
            "primary=\(lcErrorName(stats.systemError)) pages=\(stats.pagesRead)/\(stats.pagesTotal) " +
            "entropy=\(String(format: "%.2f", stats.entropyBefore))->\(String(format: "%.2f", stats.entropyAfter))"
        collector.append(entry)
        for index in 0..<Int(stats.attemptCount) {
            let attempt = lcAttempt(at: index, in: stats)
            collector.append("  \(lcModeName(attempt.mode)) status=\(attempt.result) " +
                "mremap=\(attempt.mremapReturn)(\(lcErrorName(attempt.systemError))) " +
                "mmap=\(lcErrorName(attempt.mmapErrno)) sig=\(lcErrorName(attempt.signatureErrno)) " +
                "pages=\(attempt.pagesRead)/\(attempt.pagesTotal) hard=\(attempt.hardOk) verdict=\(attempt.verdict)")
        }

        if status == Int32(LC_STORE_FAIRPLAY_CANCELLED) { throw CancellationError() }
        guard status == Int32(LC_STORE_FAIRPLAY_SUCCESS) else {
            switch status {
            case Int32(LC_STORE_FAIRPLAY_UNSUPPORTED):
                throw LCFairPlayError.systemFairPlayUnsupported
            case Int32(LC_STORE_FAIRPLAY_SYSTEM_REJECTED):
                throw LCFairPlayError.systemFairPlayRejected(
                    systemError: stats.systemError,
                    pagesRead: stats.pagesRead,
                    pagesTotal: stats.pagesTotal
                )
            case Int32(LC_STORE_FAIRPLAY_INVALID_RANGE):
                throw LCFairPlayError.invalidEncryptionRange
            case Int32(LC_STORE_FAIRPLAY_MAPPING_FAILED):
                if stats.systemError == ENOMEM {
                    throw LCFairPlayError.systemFairPlayNoContext
                }
                throw LCFairPlayError.systemFairPlayIO
            case Int32(LC_STORE_FAIRPLAY_HEURISTIC_REJECTED):
                throw LCFairPlayError.systemFairPlayHeuristicRejected
            case Int32(LC_STORE_FAIRPLAY_UNCHANGED):
                throw LCFairPlayError.systemFairPlayIO
            default:
                throw LCFairPlayError.systemFairPlayIO
            }
        }
    }

    private static func lcErrorName(_ value: Int32) -> String {
        if value == 0 { return "ok" }
        if value == EPERM { return "EPERM" }
        if value == EACCES { return "EACCES" }
        if value == ENOMEM { return "ENOMEM" }
        if value == EINVAL { return "EINVAL" }
        if value == ENOTSUP { return "ENOTSUP" }
        if value == ENOSYS { return "ENOSYS" }
        return "errno\(value)"
    }
}
