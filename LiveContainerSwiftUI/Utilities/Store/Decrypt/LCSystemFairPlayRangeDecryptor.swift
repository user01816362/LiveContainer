//  LCSystemFairPlayRangeDecryptor.swift
//  LiveContainerSwiftUI
//
//  Swift boundary for one validated encrypted Mach-O range.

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

enum LCSystemFairPlayRangeDecryptor {
    static func decrypt(
        fileURL: URL,
        slice: LCFairPlaySlice,
        cancellation: LCSystemFairPlayCancellation,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard slice.base >= 0, slice.offset >= 0, slice.size > 0,
              slice.base <= Int.max - slice.offset else {
            throw LCFairPlayError.invalidEncryptionRange
        }
        let fileOffset = UInt64(slice.base + slice.offset)
        let length = UInt64(slice.size)
        let context = LCSystemFairPlayPollContext(cancellation: cancellation, progress: onProgress)
        let contextPointer = Unmanaged.passUnretained(context).toOpaque()
        let (status, systemError, pagesRead, pagesTotal) = await withTaskCancellationHandler {
            withExtendedLifetime(context) {
                var stats = LCStoreFairPlayRangeStats()
                let status = fileURL.path.withCString { path in
                    LCStoreFairPlayDecryptRange(
                        path,
                        fileOffset,
                        length,
                        slice.cpu,
                        slice.subtype,
                        lcSystemFairPlayPoll,
                        contextPointer,
                        &stats
                    )
                }
                return (status, stats.systemError, stats.pagesRead, stats.pagesTotal)
            }
        } onCancel: {
            cancellation.cancel()
        }

        if status == Int32(LC_STORE_FAIRPLAY_CANCELLED) { throw CancellationError() }
        guard status == Int32(LC_STORE_FAIRPLAY_SUCCESS) else {
            switch status {
            case Int32(LC_STORE_FAIRPLAY_UNSUPPORTED):
                throw LCFairPlayError.systemFairPlayUnsupported
            case Int32(LC_STORE_FAIRPLAY_SYSTEM_REJECTED):
                throw LCFairPlayError.systemFairPlayRejected(
                    systemError: systemError,
                    pagesRead: pagesRead,
                    pagesTotal: pagesTotal
                )
            case Int32(LC_STORE_FAIRPLAY_INVALID_RANGE):
                throw LCFairPlayError.invalidEncryptionRange
            case Int32(LC_STORE_FAIRPLAY_MAPPING_FAILED),
                 Int32(LC_STORE_FAIRPLAY_READ_FAILED),
                 Int32(LC_STORE_FAIRPLAY_WRITE_FAILED),
                 Int32(LC_STORE_FAIRPLAY_UNCHANGED):
                throw LCFairPlayError.systemFairPlayIO
            case Int32(LC_STORE_FAIRPLAY_INCOMPLETE):
                throw LCFairPlayError.incompleteDecryption
            default:
                throw LCFairPlayError.systemFairPlayIO
            }
        }
    }
}
