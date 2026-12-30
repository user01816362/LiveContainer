//
//  LCLinuxWorkspaceManager.swift
//  LiveContainerSwiftUI
//
//  SwiptermKit + SwiptermKernel on-device Linux OS lifecycle manager:
//  core observable state, iOS background/memory lifecycle, container start/stop/delete,
//  interactive terminal sessions, bounded non-interactive exec, host mounts, and ports.
//

import Foundation
import Observation
import SwiptermKernel
import SwiptermKit

#if canImport(UIKit)
import UIKit
#endif

// MARK: - Clipboard Bridge

private struct LCLinuxClipboardBridge: LinuxClipboard {
    func read(mime: String) throws -> Data? {
        #if canImport(UIKit)
        guard mime.hasPrefix("text/") || mime == "UTF8_STRING" || mime == "STRING" else {
            return nil
        }
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                guard let string = UIPasteboard.general.string else { return nil }
                return Data(string.utf8)
            }
        }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                guard let string = UIPasteboard.general.string else { return nil }
                return Data(string.utf8)
            }
        }
        #else
        return nil
        #endif
    }

    func write(_ items: [LinuxClipboardItem]) {
        #if canImport(UIKit)
        guard let textItem = items.first(where: {
            $0.mime.hasPrefix("text/plain") || $0.mime == "UTF8_STRING" || $0.mime == "STRING"
        }), let string = String(data: textItem.data, encoding: .utf8) else {
            return
        }
        Task { @MainActor in
            UIPasteboard.general.string = string
        }
        #endif
    }
}

// MARK: - Workspace Manager

@MainActor
@Observable
final class LCLinuxWorkspaceManager {
    static let shared = LCLinuxWorkspaceManager()

    var containers: [LCLinuxContainerRecord] = []
    var selectedContainerId: String? {
        didSet {
            if let selectedContainerId {
                UserDefaults.standard.set(selectedContainerId, forKey: Self.selectedContainerDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.selectedContainerDefaultsKey)
            }
        }
    }
    private(set) var runtimeState: LCLinuxRuntimeState = .stopped
    private(set) var activeContainerId: String?
    private(set) var sessions: [LCLinuxTerminalSession] = []
    var activeSessionId: UUID?
    var preferences: LCLinuxTerminalPreferences = .defaultPreferences
    private(set) var statusMessage: String?
    var lastError: String?
    private(set) var operationProgress: Double = 0
    private(set) var isOperating: Bool = false
    private(set) var forwardedPorts: [ContainerPort] = []
    private(set) var networkStatus: ContainerNetworkStatus?
    private(set) var customFontFamilies: [String] = []

    @ObservationIgnored internal var runtime: LinuxRuntime?
    @ObservationIgnored internal var hasLoaded = false
    @ObservationIgnored internal var sessionCounter = 0
    @ObservationIgnored internal var bootGeneration: UInt64 = 0
    @ObservationIgnored internal var operationGeneration: UInt64 = 0
    @ObservationIgnored internal var isTransitioning = false
    @ObservationIgnored private var isSuspendedByBackground = false
    @ObservationIgnored private let lifecycleQueue = DispatchQueue(
        label: "com.livecontainer.linux.lifecycle",
        qos: .userInitiated
    )
    @ObservationIgnored private var lifecycleObservers: [NSObjectProtocol] = []

    nonisolated internal static let selectedContainerDefaultsKey = "LCLinuxWorkspace.selectedContainerId"
    nonisolated internal static let presetProvisionedMarkerPath = "/etc/.lc_preset_provisioned"
    nonisolated internal static let basePathEnv = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    nonisolated internal static let maxExecOutputBytes = 2 * 1024 * 1024
    nonisolated internal static let defaultMaxGuestReadBytes = 16 * 1024 * 1024

    var activeContainer: LCLinuxContainerRecord? {
        if let activeId = activeContainerId,
           let match = containers.first(where: { $0.id == activeId }) {
            return match
        }
        if let selectedId = selectedContainerId,
           let match = containers.first(where: { $0.id == selectedId }) {
            return match
        }
        return containers.first
    }

    var isRunning: Bool {
        runtime != nil && runtimeState.isRunning
    }

    var topBarStatusBadge: String? {
        switch runtimeState {
        case .running(let containerId):
            if let container = containers.first(where: { $0.id == containerId }) {
                return container.name
            }
            return "Linux"
        case .booting:
            return "Booting…"
        case .provisioning:
            return "Installing…"
        case .stopping:
            return "Stopping…"
        case .stopped, .failed:
            return nil
        }
    }

    private init() {
        #if canImport(UIKit)
        let center = NotificationCenter.default
        lifecycleObservers.append(
            center.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reclaimMemory()
                }
            }
        )
        lifecycleObservers.append(
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleDidEnterBackground()
                }
            }
        )
        lifecycleObservers.append(
            center.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleWillEnterForeground()
                }
            }
        )
        #endif
    }

    // MARK: - Internal State Mutators for Sibling Extensions

    internal func setRuntimeState(_ state: LCLinuxRuntimeState) {
        runtimeState = state
    }

    internal func setStatusMessage(_ message: String?) {
        statusMessage = message
    }

    internal func setOperationProgress(_ progress: Double) {
        operationProgress = progress
    }

    internal func setIsOperating(_ operating: Bool) {
        isOperating = operating
    }

    /// Requests cancellation of the current install/import/export at the next
    /// safe boundary. The operation's catch block cleans up partial files.
    func cancelCurrentOperation() {
        guard isOperating else { return }
        operationGeneration &+= 1
        setStatusMessage("Cancelling…")
    }

    internal func setForwardedPorts(_ ports: [ContainerPort]) {
        forwardedPorts = ports
    }

    internal func setCustomFontFamilies(_ families: [String]) {
        customFontFamilies = families
    }

    // MARK: - Delete & Update Container Config

    func deleteOS(containerId: String) async throws {
        ensureLoaded()
        guard !isOperating, !isTransitioning else {
            throw LCLinuxError.operationInProgress
        }
        guard containers.contains(where: { $0.id == containerId }) else {
            throw LCLinuxError.containerNotFound(containerId)
        }

        isOperating = true
        defer { isOperating = false }

        if activeContainerId == containerId {
            await stopOS()
        }

        let rootURL = containerRootURL(for: containerId)
        try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            if fm.fileExists(atPath: rootURL.path) {
                try fm.removeItem(at: rootURL)
            }
        }.value

        containers.removeAll { $0.id == containerId }
        if selectedContainerId == containerId {
            selectedContainerId = containers.first?.id
        }
        persistContainers()
    }

    func updateContainerConfig(_ record: LCLinuxContainerRecord) throws {
        ensureLoaded()
        guard let index = containers.firstIndex(where: { $0.id == record.id }) else {
            throw LCLinuxError.containerNotFound(record.id)
        }
        let trimmedName = record.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty {
            containers[index].name = trimmedName
        }
        let trimmedShell = record.defaultShell.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedShell.isEmpty {
            containers[index].defaultShell = trimmedShell
        }
        containers[index].memoryLimitMB = max(256, record.memoryLimitMB)
        containers[index].cpuCount = max(1, record.cpuCount)
        containers[index].hostMounts = record.hostMounts
        persistContainers()
    }

    // MARK: - Boot, Stop, Restart & Lifecycle

    func startOS(containerId: String? = nil) async throws {
        ensureLoaded()
        guard !isOperating, !isTransitioning else {
            throw LCLinuxError.operationInProgress
        }

        let resolvedId = containerId ?? selectedContainerId ?? containers.first?.id
        guard let targetId = resolvedId else {
            throw LCLinuxError.noContainerConfigured
        }
        guard containers.contains(where: { $0.id == targetId }) else {
            throw LCLinuxError.containerNotFound(targetId)
        }

        if isRunning, activeContainerId == targetId {
            return
        }

        bootGeneration &+= 1
        let myGen = bootGeneration
        isTransitioning = true
        defer {
            if bootGeneration == myGen {
                isTransitioning = false
            }
        }

        if isRunning || runtime != nil {
            await stopOSInternal(incrementGeneration: false)
            guard bootGeneration == myGen else {
                throw CancellationError()
            }
        }

        guard let record = containers.first(where: { $0.id == targetId }) else {
            throw LCLinuxError.containerNotFound(targetId)
        }

        let rootURL = containerRootURL(for: record.id)
        guard LinuxRootImage.isInstalled(at: rootURL) else {
            throw LCLinuxError.containerNotInstalled(record.name)
        }

        lastError = nil
        selectedContainerId = record.id
        isSuspendedByBackground = false
        runtimeState = .booting("Booting \(record.name)…")
        statusMessage = "Booting \(record.name)…"

        let enabledMounts = record.hostMounts.filter(\.enabled)
        let fm = FileManager.default
        for mount in enabledMounts {
            let hostURL = URL(fileURLWithPath: mount.hostPath, isDirectory: true)
            if !fm.fileExists(atPath: hostURL.path) {
                try? fm.createDirectory(at: hostURL, withIntermediateDirectories: true)
            }
        }

        let hostname = Self.sanitizedHostname(from: record.name)
        let forwardingMap = Dictionary(
            forwardedPorts.map { ($0, true) },
            uniquingKeysWith: { _, latest in latest }
        )
        let bootedId = record.id

        let configuration = LinuxRuntime.Configuration(
            root: rootURL,
            initMode: .managed,
            kernel: .native(.swipterm),
            hostname: hostname,
            forwarding: forwardingMap,
            blocksDevicePairing: false,
            consoleOutput: nil,
            haltHandler: { [weak self] reason in
                Task { @MainActor [weak self] in
                    self?.handleRuntimeHalt(reason, containerId: bootedId)
                }
            },
            clipboard: LCLinuxClipboardBridge()
        )

        var bootedRuntime: LinuxRuntime?
        do {
            let rt = try await LinuxRuntime.boot(configuration) { rt in
                try? await rt.fileSystem.createDirectory("/tmp", permissions: 0o1777, withIntermediateDirectories: true)
                try? await rt.fileSystem.createDirectory("/mnt", permissions: 0o755, withIntermediateDirectories: true)
                for mount in enabledMounts {
                    let hostURL = URL(fileURLWithPath: mount.hostPath, isDirectory: true)
                    try? await rt.fileSystem.createDirectory(mount.guestPath, permissions: 0o755, withIntermediateDirectories: true)
                    try? await rt.mount(hostURL, at: mount.guestPath, readOnly: mount.readOnly)
                }
            }
            bootedRuntime = rt

            guard bootGeneration == myGen else {
                await shutdownRuntime(rt)
                throw CancellationError()
            }

            try? await rt.waitReady(timeout: 20)
            guard bootGeneration == myGen else {
                await shutdownRuntime(rt)
                throw CancellationError()
            }

            // Sync GitHub credentials & git credential helper into the booted guest
            await LCLinuxGitHubService.shared.configureGuestGitHubEnvironment(on: rt)
            guard bootGeneration == myGen else {
                await shutdownRuntime(rt)
                throw CancellationError()
            }

            // First-boot software preset provisioning
            await runFirstBootProvisioningIfNeeded(record: record, runtime: rt, generation: myGen)
            guard bootGeneration == myGen else {
                await shutdownRuntime(rt)
                throw CancellationError()
            }

            rt.network.observe { [weak self] in
                Task { @MainActor [weak self] in
                    self?.refreshNetworkStatus()
                }
            }

            runtime = rt
            activeContainerId = record.id
            networkStatus = rt.network.status

            if let idx = containers.firstIndex(where: { $0.id == record.id }) {
                containers[idx].lastBootedAt = Date()
                containers[idx].isInstalled = true
                persistContainers()
                refreshContainerDiskUsageAsync(for: record.id)
            }

            runtimeState = .running(containerId: record.id)
            statusMessage = "\(record.name) running"
            LCLinuxBackgroundKeepAlive.shared.updateContainerActive(true)
        } catch {
            if let rt = bootedRuntime, runtime !== rt {
                await shutdownRuntime(rt)
            }
            guard bootGeneration == myGen else {
                throw error
            }
            runtime = nil
            activeContainerId = nil
            networkStatus = nil
            runtimeState = .failed(error.localizedDescription)
            lastError = error.localizedDescription
            statusMessage = nil
            throw error
        }
    }

    func stopOS() async {
        await stopOSInternal(incrementGeneration: true)
    }

    internal func stopOSInternal(incrementGeneration: Bool) async {
        if incrementGeneration {
            bootGeneration &+= 1
            isTransitioning = false
        }
        let stopGen = bootGeneration
        let wasSuspendedByBackground = isSuspendedByBackground
        isSuspendedByBackground = false
        LCLinuxBackgroundKeepAlive.shared.updateContainerActive(false)

        guard runtime != nil || isRunning else {
            runtimeState = .stopped
            activeContainerId = nil
            statusMessage = nil
            return
        }

        runtimeState = .stopping
        statusMessage = "Stopping Linux OS…"

        for session in sessions {
            session.close()
        }
        sessions.removeAll()
        activeSessionId = nil

        let activeRuntime = runtime
        runtime = nil
        activeContainerId = nil
        networkStatus = nil

        if let activeRuntime {
            if wasSuspendedByBackground {
                // A queued background suspend must be drained and resumed
                // before shutdown, or the suspended runtime can hang on teardown.
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    lifecycleQueue.async {
                        activeRuntime.resume()
                        continuation.resume()
                    }
                }
            }
            await shutdownRuntime(activeRuntime)
        }

        if !incrementGeneration || bootGeneration == stopGen {
            runtimeState = .stopped
            statusMessage = nil
        }
    }

    func restartOS() async throws {
        let targetId = activeContainerId ?? selectedContainerId ?? containers.first?.id
        await stopOS()
        try await startOS(containerId: targetId)
    }

    func reclaimMemory() {
        guard let rt = runtime else { return }
        lifecycleQueue.async {
            rt.reclaimMemory()
        }
    }

    private func handleDidEnterBackground() {
        guard let rt = runtime, isRunning else { return }
        if LCLinuxBackgroundKeepAlive.shared.isKeepingBackgroundAlive {
            // Low-precision location keep-alive is active: leave the container
            // running so forwarded ports stay reachable from other apps.
            return
        }
        isSuspendedByBackground = true
        lifecycleQueue.async {
            rt.suspend()
            rt.reclaimMemory()
        }
    }

    func setBackgroundKeepAlive(_ method: LCLinuxBackgroundKeepAlive.Method) -> String {
        LCLinuxBackgroundKeepAlive.shared.setMethod(method, containerActive: isRunning)
        return LCLinuxBackgroundKeepAlive.shared.statusDescription
    }

    private func handleWillEnterForeground() {
        guard isSuspendedByBackground, let rt = runtime, isRunning else {
            isSuspendedByBackground = false
            return
        }
        isSuspendedByBackground = false
        lifecycleQueue.async {
            rt.resume()
        }
    }

    internal func shutdownRuntime(_ rt: LinuxRuntime) async {
        await Task.detached(priority: .userInitiated) {
            rt.shutdown()
        }.value
    }

    func syncGitHubEnvironmentIfRunning() async {
        guard let rt = runtime, isRunning else { return }
        await LCLinuxGitHubService.shared.configureGuestGitHubEnvironment(on: rt)
    }

    // MARK: - Interactive Terminal Sessions

    func createSession(
        title: String? = nil,
        workingDirectory: String? = nil,
        initialCommand: String? = nil,
        tag: String? = nil
    ) async throws -> LCLinuxTerminalSession {
        ensureLoaded()
        if !isRunning {
            try await startOS()
        }
        guard let rt = runtime, let containerId = activeContainerId else {
            throw LCLinuxError.runtimeNotRunning
        }

        let container = containers.first(where: { $0.id == containerId })
        let effectiveWorkDir = (workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "/root"
        let env = buildGuestEnvironment()
        let terminal = try await rt.makeTerminal(size: TerminalSize(columns: 80, rows: 24))

        let desiredShell = container?.defaultShell.trimmingCharacters(in: .whitespacesAndNewlines) ?? "/bin/sh"
        let process = try await launchInteractiveShell(
            on: rt,
            terminal: terminal,
            desiredShell: desiredShell,
            distroDefaultShell: container?.distro.defaultShellPath ?? "/bin/sh",
            workingDirectory: effectiveWorkDir,
            environment: env
        )

        sessionCounter += 1
        let resolvedTitle = (title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "Shell \(sessionCounter)"

        let session = LCLinuxTerminalSession(
            tag: tag,
            title: resolvedTitle,
            containerId: containerId,
            workingDirectory: effectiveWorkDir,
            terminal: terminal,
            process: process
        )

        sessions.append(session)
        activeSessionId = session.id

        if let initialCommand {
            let trimmedCommand = initialCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedCommand.isEmpty {
                session.sendCommand(trimmedCommand)
            }
        }

        return session
    }

    func closeSession(id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let session = sessions.remove(at: index)
        session.close()
        if activeSessionId == id {
            activeSessionId = sessions.indices.contains(index)
                ? sessions[index].id
                : sessions.last?.id
        }
    }

    func reorderSessions(_ orderedIDs: [UUID]) {
        let lookup = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        var reordered: [LCLinuxTerminalSession] = []
        reordered.reserveCapacity(sessions.count)
        var seen = Set<UUID>()
        for id in orderedIDs {
            if let session = lookup[id], seen.insert(id).inserted {
                reordered.append(session)
            }
        }
        for session in sessions where seen.insert(session.id).inserted {
            reordered.append(session)
        }
        sessions = reordered
    }

    // MARK: - Non-Interactive Command Execution

    func exec(
        command: String,
        workingDirectory: String? = nil,
        timeoutSeconds: Double = 60,
        containerId: String? = nil
    ) async throws -> LCLinuxExecResult {
        let rt = try await ensureRunningRuntime(containerId: containerId)
        return try await execOnRuntime(
            rt,
            command: command,
            workingDirectory: workingDirectory,
            timeoutSeconds: timeoutSeconds
        )
    }

    // MARK: - Host Mounts & Port Forwarding

    func toggleMount(containerId: String, mountId: String, enabled: Bool) async throws {
        ensureLoaded()
        guard let containerIndex = containers.firstIndex(where: { $0.id == containerId }) else {
            throw LCLinuxError.containerNotFound(containerId)
        }
        guard let mountIndex = containers[containerIndex].hostMounts.firstIndex(where: { $0.id == mountId }) else {
            return
        }

        containers[containerIndex].hostMounts[mountIndex].enabled = enabled
        let mount = containers[containerIndex].hostMounts[mountIndex]
        persistContainers()

        if activeContainerId == containerId, let rt = runtime, isRunning {
            if enabled {
                let hostURL = URL(fileURLWithPath: mount.hostPath, isDirectory: true)
                if !FileManager.default.fileExists(atPath: hostURL.path) {
                    try? FileManager.default.createDirectory(at: hostURL, withIntermediateDirectories: true)
                }
                try? await rt.fileSystem.createDirectory(mount.guestPath, permissions: 0o755, withIntermediateDirectories: true)
                try await rt.mount(hostURL, at: mount.guestPath, readOnly: mount.readOnly)
            } else {
                try await rt.unmount(at: mount.guestPath)
            }
        }
    }

    func setPortForwarding(
        port: UInt16,
        proto: ContainerPort.TransportProtocol,
        enabled: Bool
    ) throws {
        ensureLoaded()
        let linuxPort = ContainerPort(proto, port)
        if enabled {
            if !forwardedPorts.contains(linuxPort) {
                forwardedPorts.append(linuxPort)
                forwardedPorts.sort { lhs, rhs in
                    if lhs.number != rhs.number {
                        return lhs.number < rhs.number
                    }
                    return lhs.transportProtocol.rawValue < rhs.transportProtocol.rawValue
                }
            }
        } else {
            forwardedPorts.removeAll { $0 == linuxPort }
        }
        persistForwardedPorts()

        if let rt = runtime {
            rt.network.setForwarding(linuxPort, enabled: enabled)
            networkStatus = rt.network.status
        }
    }

    // MARK: - Internal Runtime Helpers

    internal func ensureRunningRuntime(containerId: String?) async throws -> LinuxRuntime {
        ensureLoaded()
        if let requestedId = containerId {
            if !isRunning || activeContainerId != requestedId {
                try await startOS(containerId: requestedId)
            }
        } else if !isRunning {
            try await startOS()
        }
        guard let rt = runtime else {
            throw LCLinuxError.runtimeNotRunning
        }
        if let requestedId = containerId, activeContainerId != requestedId {
            throw LCLinuxError.runtimeNotRunning
        }
        return rt
    }

    private func launchInteractiveShell(
        on rt: LinuxRuntime,
        terminal: LinuxTerminal,
        desiredShell: String,
        distroDefaultShell: String,
        workingDirectory: String,
        environment: [String: String]
    ) async throws -> LinuxProcess {
        let shouldSpawnExplicitShell = !desiredShell.isEmpty && desiredShell != distroDefaultShell
        if shouldSpawnExplicitShell, (try? await rt.fileSystem.stat(desiredShell)) != nil {
            let config = LinuxProcess.Configuration(
                executablePath: desiredShell,
                arguments: ["-l"],
                environment: environment,
                workingDirectory: workingDirectory,
                standardInput: .terminal(terminal),
                standardOutput: .terminal(terminal),
                standardError: .terminal(terminal)
            )
            if let proc = try? await rt.spawn(config) {
                return proc
            }
        }

        if let loginProcess = try? await rt.login(
            user: "root",
            on: terminal,
            workingDirectory: workingDirectory,
            command: nil,
            environment: environment
        ) {
            return loginProcess
        }

        var candidateShells: [String] = []
        for candidate in [desiredShell, "/bin/bash", "/bin/sh"] where !candidate.isEmpty && !candidateShells.contains(candidate) {
            candidateShells.append(candidate)
        }

        var lastSpawnError: Error = LinuxError.ENOENT
        for shellPath in candidateShells {
            let config = LinuxProcess.Configuration(
                executablePath: shellPath,
                arguments: ["-l"],
                environment: environment,
                workingDirectory: workingDirectory,
                standardInput: .terminal(terminal),
                standardOutput: .terminal(terminal),
                standardError: .terminal(terminal)
            )
            do {
                return try await rt.spawn(config)
            } catch {
                lastSpawnError = error
            }
        }
        throw lastSpawnError
    }

    internal func execOnRuntime(
        _ rt: LinuxRuntime,
        command: String,
        workingDirectory: String?,
        timeoutSeconds: Double
    ) async throws -> LCLinuxExecResult {
        let start = Date()
        let execId = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let execDir = "/tmp/.lc_exec"
        let cmdScriptPath = "\(execDir)/\(execId).cmd.sh"
        let runScriptPath = "\(execDir)/\(execId).run.sh"
        let stdoutPath = "\(execDir)/\(execId).out"
        let stderrPath = "\(execDir)/\(execId).err"

        var cleanedUp = false
        let cleanupPaths = [
            cmdScriptPath,
            runScriptPath,
            stdoutPath,
            stderrPath,
            "\(stdoutPath).cap",
            "\(stderrPath).cap"
        ]
        defer {
            if !cleanedUp {
                Task.detached(priority: .utility) {
                    for path in cleanupPaths {
                        try? await rt.fileSystem.removeFile(path)
                    }
                }
            }
        }

        try? await rt.fileSystem.createDirectory(execDir, permissions: 0o777, withIntermediateDirectories: true)
        try await rt.fileSystem.writeFile(cmdScriptPath, contents: Data((command + "\n").utf8), permissions: 0o700)

        let runnerScript = """
        #!/bin/sh
        exec >\(LCLinuxShellQuote.quote(stdoutPath)) 2>\(LCLinuxShellQuote.quote(stderrPath))
        if [ -r /etc/profile.d/livecontainer-github.sh ]; then
          . /etc/profile.d/livecontainer-github.sh
        fi
        exec /bin/sh \(LCLinuxShellQuote.quote(cmdScriptPath))
        """
        try await rt.fileSystem.writeFile(runScriptPath, contents: Data(runnerScript.utf8), permissions: 0o700)

        let env = buildGuestEnvironment()
        let effectiveWorkDir: String? = workingDirectory.flatMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : Self.normalizeGuestPath(trimmed)
        }
        let config = LinuxProcess.Configuration(
            executablePath: "/bin/sh",
            arguments: [runScriptPath],
            environment: env,
            workingDirectory: effectiveWorkDir,
            standardInput: .null,
            standardOutput: .null,
            standardError: .null
        )

        let process = try await rt.spawn(config)
        let outcome = await waitForProcess(process, timeoutSeconds: timeoutSeconds)

        let outputLimit = Self.maxExecOutputBytes
        await capGuestFiles([stdoutPath, stderrPath], to: outputLimit, on: rt)

        let stdoutData = (try? await rt.fileSystem.contents(of: stdoutPath)) ?? Data()
        let stderrData = (try? await rt.fileSystem.contents(of: stderrPath)) ?? Data()

        cleanedUp = true
        for path in cleanupPaths {
            try? await rt.fileSystem.removeFile(path)
        }

        let duration = Date().timeIntervalSince(start)
        let stdout = Self.decodeBoundedExecOutput(stdoutData, maxBytes: outputLimit)
        let stderr = Self.decodeBoundedExecOutput(stderrData, maxBytes: outputLimit)

        let exitCode: Int32
        let signal: Int32?
        switch outcome.termination {
        case .exited(let code):
            exitCode = code
            signal = nil
        case .signaled(let sig):
            exitCode = 128 + sig.rawValue
            signal = sig.rawValue
        case nil:
            exitCode = outcome.timedOut ? 124 : 1
            signal = outcome.timedOut ? ProcessSignal.kill.rawValue : nil
        }

        return LCLinuxExecResult(
            command: command,
            exitCode: exitCode,
            signal: signal,
            stdout: stdout,
            stderr: stderr,
            durationSeconds: duration,
            timedOut: outcome.timedOut
        )
    }

    private func capGuestFiles(_ paths: [String], to maxBytes: Int, on rt: LinuxRuntime) async {
        guard !paths.isEmpty, maxBytes > 0 else { return }
        let limit = maxBytes + 1
        let script = """
        limit=\(limit)
        for f in "$@"; do
          [ -f "$f" ] || continue
          sz=$(stat -L -c '%s' "$f" 2>/dev/null || ls -Ln -- "$f" 2>/dev/null | awk '{print $5}' || echo 0)
          if [ "$sz" -gt "$limit" ] 2>/dev/null; then
            truncate -s "$limit" "$f" 2>/dev/null || { head -c "$limit" "$f" > "$f.cap" 2>/dev/null && mv -f "$f.cap" "$f"; }
          fi
        done
        """
        let config = LinuxProcess.Configuration(
            executablePath: "/bin/sh",
            arguments: ["-c", script, "--"] + paths,
            environment: ["PATH": Self.basePathEnv],
            workingDirectory: "/",
            standardInput: .null,
            standardOutput: .null,
            standardError: .null
        )
        if let proc = try? await rt.spawn(config) {
            _ = await waitForProcess(proc, timeoutSeconds: 5)
        }
    }

    internal func waitForProcess(
        _ process: LinuxProcess,
        timeoutSeconds: Double
    ) async -> (termination: ProcessTermination?, timedOut: Bool) {
        let clampedTimeout = max(timeoutSeconds, 0.5)
        return await withTaskGroup(of: (ProcessTermination?, Bool).self) { group in
            group.addTask {
                let term = await process.termination
                return (term, false)
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(clampedTimeout))
                if !Task.isCancelled {
                    try? process.send(.kill)
                }
                return (nil, true)
            }

            let first = await group.next() ?? (nil, true)
            group.cancelAll()
            if first.1 {
                try? process.send(.kill)
            }
            return first
        }
    }

    private func buildGuestEnvironment() -> [String: String] {
        var env: [String: String] = [
            "PATH": Self.basePathEnv,
            "HOME": "/root",
            "USER": "root",
            "LOGNAME": "root",
            "TERM": "xterm-256color",
            "COLORTERM": "truecolor",
            "LANG": "C.UTF-8",
            "LC_ALL": "C.UTF-8"
        ]
        for (key, value) in LCLinuxGitHubService.shared.linuxEnvironmentVariables() {
            env[key] = value
        }
        return env
    }

    private func handleRuntimeHalt(_ reason: LinuxRuntime.HaltReason, containerId: String) {
        guard activeContainerId == containerId else { return }
        isSuspendedByBackground = false
        for session in sessions {
            session.close()
        }
        sessions.removeAll()
        activeSessionId = nil
        runtime = nil
        activeContainerId = nil
        networkStatus = nil

        switch reason {
        case .reboot:
            runtimeState = .stopped
            Task {
                try? await startOS(containerId: containerId)
            }
        case .powerOff:
            runtimeState = .stopped
            statusMessage = "Linux OS powered off"
        case .exited:
            runtimeState = .stopped
            statusMessage = "Linux runtime exited"
        }
    }

    private func refreshNetworkStatus() {
        networkStatus = runtime?.network.status
    }

    // MARK: - Shared Pure Helpers

    nonisolated internal static func sanitizedHostname(from name: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        let lower = name.lowercased().replacingOccurrences(of: " ", with: "-")
        let filtered = String(lower.unicodeScalars.filter { allowed.contains($0) })
        let trimmed = filtered.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "livecontainer-linux" : String(trimmed.prefix(48))
    }

    nonisolated internal static func normalizeGuestPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "/" }
        let rooted = trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
        var components: [Substring] = []
        for component in rooted.split(separator: "/") {
            if component == "." || component.isEmpty {
                continue
            } else if component == ".." {
                _ = components.popLast()
            } else {
                components.append(component)
            }
        }
        return "/" + components.joined(separator: "/")
    }

    nonisolated internal static func decodeBoundedExecOutput(_ data: Data, maxBytes: Int) -> String {
        if data.count > maxBytes {
            let prefix = data.prefix(maxBytes)
            return String(decoding: prefix, as: UTF8.self) + "\n... [output truncated at 2 MiB]"
        }
        return String(decoding: data, as: UTF8.self)
    }
}
