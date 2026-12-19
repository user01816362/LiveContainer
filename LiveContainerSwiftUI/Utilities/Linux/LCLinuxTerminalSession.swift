//
//  LCLinuxTerminalSession.swift
//  LiveContainerSwiftUI
//
//  Interactive Linux PTY session with FIFO-ordered input stream, buffered
//  output delivery, immutable session tagging, and clean process teardown.
//

import Foundation
import Observation
import SwiptermKit

@MainActor
@Observable
final class LCLinuxTerminalSession: Identifiable {
    let id: UUID
    let tag: String?
    var title: String
    let containerId: String
    var workingDirectory: String
    private(set) var isAlive: Bool

    @ObservationIgnored private let terminal: LinuxTerminal
    @ObservationIgnored private let process: LinuxProcess
    @ObservationIgnored private let inputContinuation: AsyncStream<Data>.Continuation
    @ObservationIgnored private var inputTask: Task<Void, Never>?
    @ObservationIgnored private var outputTask: Task<Void, Never>?
    @ObservationIgnored private var terminationTask: Task<Void, Never>?
    @ObservationIgnored private var outputHandler: (@MainActor (Data) -> Void)?
    @ObservationIgnored private var pendingBuffer = Data()
    @ObservationIgnored private static let maxBufferedBytes = 256 * 1024

    init(
        id: UUID = UUID(),
        tag: String? = nil,
        title: String,
        containerId: String,
        workingDirectory: String,
        terminal: LinuxTerminal,
        process: LinuxProcess,
        onExit: (@MainActor (UUID) -> Void)? = nil
    ) {
        self.id = id
        self.tag = tag
        self.title = title
        self.containerId = containerId
        self.workingDirectory = workingDirectory
        self.isAlive = true
        self.terminal = terminal
        self.process = process

        let (inputStream, inputContinuation) = AsyncStream<Data>.makeStream()
        self.inputContinuation = inputContinuation

        let term = terminal
        self.inputTask = Task.detached(priority: .userInitiated) {
            for await chunk in inputStream {
                if Task.isCancelled { break }
                await term.write(chunk)
            }
        }

        self.outputTask = Task { @MainActor [weak self] in
            for await chunk in term.output {
                guard let self, !Task.isCancelled else { break }
                guard !chunk.isEmpty else { continue }
                if let handler = self.outputHandler {
                    handler(chunk)
                } else {
                    self.pendingBuffer.append(chunk)
                    if self.pendingBuffer.count > Self.maxBufferedBytes {
                        let overflow = self.pendingBuffer.count - Self.maxBufferedBytes
                        self.pendingBuffer.removeFirst(overflow)
                    }
                }
            }
        }

        let proc = process
        self.terminationTask = Task { @MainActor [weak self] in
            let termination = await proc.termination
            guard let self, !Task.isCancelled else { return }
            self.isAlive = false
            self.inputContinuation.finish()
            let exitNotice: String
            switch termination {
            case .exited(let code):
                exitNotice = "\r\n\u{001B}[90m[Process exited with code \(code)]\u{001B}[0m\r\n"
            case .signaled(let signal):
                exitNotice = "\r\n\u{001B}[90m[Process terminated by signal \(signal.rawValue)]\u{001B}[0m\r\n"
            }
            let noticeData = Data(exitNotice.utf8)
            if let handler = self.outputHandler {
                handler(noticeData)
            } else {
                self.pendingBuffer.append(noticeData)
            }
            onExit?(self.id)
        }
    }

    func sendInput(_ data: Data) {
        guard !data.isEmpty, isAlive else { return }
        inputContinuation.yield(data)
    }

    func sendCommand(_ command: String) {
        let payload = command.hasSuffix("\n") ? command : command + "\n"
        sendInput(Data(payload.utf8))
    }

    func resize(columns: UInt16, rows: UInt16) {
        guard columns > 0, rows > 0 else { return }
        terminal.resize(LinuxTerminal.Size(columns: columns, rows: rows))
    }

    func attachOutputHandler(_ handler: @escaping @MainActor (Data) -> Void) {
        outputHandler = handler
        if !pendingBuffer.isEmpty {
            let buffered = pendingBuffer
            pendingBuffer.removeAll(keepingCapacity: false)
            handler(buffered)
        }
    }

    func detachOutputHandler() {
        outputHandler = nil
    }

    func close() {
        isAlive = false
        outputHandler = nil
        inputContinuation.finish()
        inputTask?.cancel()
        inputTask = nil
        outputTask?.cancel()
        outputTask = nil
        terminationTask?.cancel()
        terminationTask = nil
        try? process.send(.kill)
        terminal.close()
    }
}
