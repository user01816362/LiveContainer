import Foundation
import apple_auth

public struct NativeDownloadTransferProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case idle
        case downloading
        case completed
        case failed
    }

    public let phase: Phase
    public let receivedBytes: Int64
    public let expectedBytes: Int64

    public var fraction: Double? {
        guard expectedBytes > 0 else { return nil }
        return min(1, max(0, Double(receivedBytes) / Double(expectedBytes)))
    }
}

/// The AppleAuth downloader is serial; the app must allow only one Store
/// download at a time while reading or cancelling this process-wide transfer.
public enum NativeDownloadTransfer {
    public static func reset() {
        LCStoreNativeResetDownloadProgress()
    }

    public static func current() -> NativeDownloadTransferProgress {
        var received: Int64 = 0
        var expected: Int64 = 0
        let rawPhase = LCStoreNativeDownloadProgress(&received, &expected)
        let phase: NativeDownloadTransferProgress.Phase
        switch rawPhase {
        case 1: phase = .downloading
        case 2: phase = .completed
        case 3: phase = .failed
        default: phase = .idle
        }
        return NativeDownloadTransferProgress(
            phase: phase,
            receivedBytes: received,
            expectedBytes: expected
        )
    }

    public static func cancel() {
        LCStoreNativeCancelDownload()
    }
}
