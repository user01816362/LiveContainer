import Foundation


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

/// One progress and cancellation handle per Store request.
public final class NativeDownloadTransfer: @unchecked Sendable {
    private let lock = NSLock()
    private var active: URLSessionTask?
    private var cancelled = false
    private var phase: NativeDownloadTransferProgress.Phase = .idle

    public init() {}

    public func download(_ source: URL, to destination: URL) async throws -> HTTPDownloadResponse {
        let session = SystemDownload()
        session.tracker = self
        defer { session.close() }
        do {
            let response = try await session.download(source, to: destination)
            finish(.completed)
            return response
        } catch {
            finish(.failed)
            throw error
        }
    }

    internal func track(_ task: URLSessionTask) {
        lock.lock()
        active = task
        phase = .downloading
        let cancelNow = cancelled
        lock.unlock()
        if cancelNow { task.cancel() }
    }

    private func finish(_ state: NativeDownloadTransferProgress.Phase) {
        lock.lock()
        active = nil
        phase = state
        lock.unlock()
    }

    public func current() -> NativeDownloadTransferProgress {
        lock.lock()
        let task = active
        let state = phase
        lock.unlock()
        return .init(phase: state, receivedBytes: task?.countOfBytesReceived ?? 0,
                     expectedBytes: task?.countOfBytesExpectedToReceive ?? -1)
    }

    public func setPaused(_ paused: Bool) -> Bool {
        lock.lock()
        let task = cancelled ? nil : active
        lock.unlock()
        guard let task, task.state == (paused ? .running : .suspended) else { return false }
        if paused { task.suspend() } else { task.resume() }
        return true
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        let task = active
        lock.unlock()
        task?.cancel()
    }
}
