//
//  LCLinuxWorkspaceManager.swift
//  LiveContainerSwiftUI
//
//  SwiptermKit + SwiptermKernel on-device Linux OS lifecycle manager,
//  OCI image puller/builder, interactive terminal sessions, non-interactive exec,
//  guest file operations, host mounts, port forwarding, and custom font registration.
//

import CoreText
import Foundation
import Observation
import SwiptermKernel
import SwiptermKit

#if canImport(UIKit)
import UIKit
#endif

// MARK: - Terminal Session

@MainActor
@Observable
final class LCLinuxTerminalSession: Identifiable {
    let id: UUID
    var title: String
    let containerId: String
    var workingDirectory: String
    private(set) var isAlive: Bool

    @ObservationIgnored private let terminal: LinuxTerminal
    @ObservationIgnored private let process: LinuxProcess
    @ObservationIgnored private var outputTask: Task<Void, Never>?
    @ObservationIgnored private var terminationTask: Task<Void, Never>?
    @ObservationIgnored private var outputHandler: (@MainActor (Data) -> Void)?
    @ObservationIgnored private var pendingBuffer = Data()
    @ObservationIgnored private static let maxBufferedBytes = 256 * 1024

    init(
        id: UUID = UUID(),
        title: String,
        containerId: String,
        workingDirectory: String,
        terminal: LinuxTerminal,
        process: LinuxProcess,
        onExit: (@MainActor (UUID) -> Void)? = nil
    ) {
        self.id = id
        self.title = title
        self.containerId = containerId
        self.workingDirectory = workingDirectory
        self.isAlive = true
        self.terminal = terminal
        self.process = process

        let term = terminal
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
        let term = terminal
        Task {
            await term.write(data)
        }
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
        outputTask?.cancel()
        outputTask = nil
        terminationTask?.cancel()
        terminationTask = nil
        try? process.send(.kill)
        terminal.close()
    }
}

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
    private(set) var forwardedPorts: [LinuxPort] = []
    private(set) var networkStatus: LinuxNetworkStatus?
    private(set) var customFontFamilies: [String] = []

    @ObservationIgnored private var runtime: LinuxRuntime?
    @ObservationIgnored private var hasLoaded = false
    @ObservationIgnored private var sessionCounter = 0

    private static let selectedContainerDefaultsKey = "LCLinuxWorkspace.selectedContainerId"
    private static let presetProvisionedMarkerPath = "/etc/.lc_preset_provisioned"
    private static let basePathEnv = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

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

    private init() {}

    // MARK: - Persistence & Loading

    private var workspaceRootURL: URL {
        LCPath.linuxWorkspacePath
    }

    private var containersDirectoryURL: URL {
        workspaceRootURL.appendingPathComponent("Containers", isDirectory: true)
    }

    private var fontsDirectoryURL: URL {
        workspaceRootURL.appendingPathComponent("Fonts", isDirectory: true)
    }

    private var containersFileURL: URL {
        workspaceRootURL.appendingPathComponent("containers.json")
    }

    private var preferencesFileURL: URL {
        workspaceRootURL.appendingPathComponent("preferences.json")
    }

    private var portsFileURL: URL {
        workspaceRootURL.appendingPathComponent("ports.json")
    }

    func ensureLoaded() {
        guard !hasLoaded else { return }
        hasLoaded = true

        ensureWorkspaceDirectories()
        loadContainers()
        loadPreferences()
        loadForwardedPorts()
        loadAndRegisterSavedFonts()

        if let savedSelected = UserDefaults.standard.string(forKey: Self.selectedContainerDefaultsKey),
           containers.contains(where: { $0.id == savedSelected }) {
            selectedContainerId = savedSelected
        } else {
            selectedContainerId = containers.first?.id
        }
    }

    func savePreferences() {
        ensureWorkspaceDirectories()
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(preferences)
            try data.write(to: preferencesFileURL, options: .atomic)
        } catch {
            lastError = "Failed to save terminal preferences: \(error.localizedDescription)"
        }
    }

    func containerRootURL(for id: String) -> URL {
        containersDirectoryURL.appendingPathComponent(id, isDirectory: true)
    }

    func defaultHostMounts() -> [LCLinuxHostMount] {
        [
            LCLinuxHostMount(
                id: "mount-projects",
                label: "Builder Projects",
                hostPath: LCPath.studioProjectsPath.path,
                guestPath: "/mnt/projects",
                readOnly: false,
                enabled: true
            ),
            LCLinuxHostMount(
                id: "mount-shared",
                label: "Linux Shared",
                hostPath: LCPath.linuxSharedPath.path,
                guestPath: "/mnt/shared",
                readOnly: false,
                enabled: true
            ),
            LCLinuxHostMount(
                id: "mount-dumps",
                label: "Decrypted Dumps",
                hostPath: LCPath.dumpsPath.path,
                guestPath: "/mnt/dumps",
                readOnly: true,
                enabled: true
            ),
            LCLinuxHostMount(
                id: "mount-modules",
                label: "Tweak Modules",
                hostPath: LCPath.modulePath.path,
                guestPath: "/mnt/modules",
                readOnly: false,
                enabled: true
            )
        ]
    }

    // MARK: - Custom Font Import & Registration

    @discardableResult
    func registerImportedFont(from url: URL) throws -> String {
        ensureLoaded()
        ensureWorkspaceDirectories()

        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let fileName = url.lastPathComponent
        let destURL = fontsDirectoryURL.appendingPathComponent(fileName)
        let fm = FileManager.default
        if fm.fileExists(atPath: destURL.path) {
            try? fm.removeItem(at: destURL)
        }
        try fm.copyItem(at: url, to: destURL)

        guard let family = try registerFontFile(at: destURL) else {
            throw LCLinuxError.fontRegistrationFailed("Could not read font family name from \(fileName).")
        }

        if !customFontFamilies.contains(family) {
            customFontFamilies.append(family)
            customFontFamilies.sort()
        }
        return family
    }

    // MARK: - OS Creation, Import, Export, Update & Delete

    func createAndInstallOS(
        name: String,
        distro: LCLinuxDistroID,
        ociReference: String? = nil,
        softwarePreset: LCLinuxSoftwarePreset = .devGitHub,
        memoryLimitMB: Int = 1024,
        cpuCount: Int = 2
    ) async throws -> LCLinuxContainerRecord {
        ensureLoaded()
        guard !isOperating else {
            throw LCLinuxError.operationInProgress
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedName.isEmpty ? distro.displayName : trimmedName
        let rawRef = (ociReference?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? distro.defaultOCIReference

        guard !rawRef.isEmpty else {
            throw LCLinuxError.invalidOCIReference(rawRef)
        }

        let parsedReference: OCIReference
        do {
            parsedReference = try OCIReference(parsing: rawRef)
        } catch {
            throw LCLinuxError.invalidOCIReference(rawRef)
        }

        let containerId = UUID().uuidString
        let rootURL = containerRootURL(for: containerId)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lc-oci-\(containerId)", isDirectory: true)

        isOperating = true
        lastError = nil
        operationProgress = 0
        runtimeState = .provisioning("Resolving \(parsedReference.description)…", 0.02)
        statusMessage = "Resolving \(parsedReference.description)…"

        defer {
            try? FileManager.default.removeItem(at: tempDir)
            isOperating = false
        }

        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

            let registryClient = OCIRegistryClient()
            let image = try await registryClient.resolve(parsedReference)

            let layers = image.layers
            let totalLayerBytes = max(layers.reduce(Int64(0)) { $0 + max($1.size, 0) }, 1)
            var downloadedBytes: Int64 = 0
            var rootLayers: [LinuxRootLayer] = []
            rootLayers.reserveCapacity(layers.count)

            for (index, layer) in layers.enumerated() {
                let layerURL = tempDir.appendingPathComponent("layer-\(index).tar")
                let baseDownloaded = downloadedBytes
                let layerLabel = "Downloading layer \(index + 1)/\(layers.count)…"
                statusMessage = layerLabel

                try await registryClient.download(layer, of: parsedReference, to: layerURL) { bytesWritten, _ in
                    let combined = Double(baseDownloaded + bytesWritten) / Double(totalLayerBytes)
                    let overall = min(0.05 + combined * 0.60, 0.65)
                    Task { @MainActor [weak self] in
                        self?.operationProgress = overall
                        self?.runtimeState = .provisioning(layerLabel, overall)
                    }
                }

                let actualSize = Self.fileSize(at: layerURL)
                let reportedSize = max(layer.size, actualSize)
                downloadedBytes += reportedSize
                rootLayers.append(LinuxRootLayer(url: layerURL, size: reportedSize))
            }

            let buildMessage = "Building Linux root filesystem…"
            statusMessage = buildMessage
            operationProgress = 0.68
            runtimeState = .provisioning(buildMessage, 0.68)

            let hostname = Self.sanitizedHostname(from: finalName)
            let builder = try LinuxRootImageBuilder(root: rootURL)
            try await builder.addLayers(rootLayers) { fraction in
                let overall = min(0.68 + fraction * 0.27, 0.95)
                Task { @MainActor [weak self] in
                    self?.operationProgress = overall
                    self?.runtimeState = .provisioning(buildMessage, overall)
                }
            }

            try Self.writeBaseGuestConfiguration(builder: builder, hostname: hostname)
            try await builder.finish()

            let detectedShell = Self.detectDefaultShell(at: rootURL, fallback: distro.defaultShellPath)
            let diskBytes = Self.directorySize(at: rootURL)
            let installed = LinuxRootImage.isInstalled(at: rootURL)

            let record = LCLinuxContainerRecord(
                id: containerId,
                name: finalName,
                distro: distro,
                ociReference: parsedReference.description,
                softwarePreset: softwarePreset,
                memoryLimitMB: max(256, memoryLimitMB),
                cpuCount: max(1, cpuCount),
                defaultShell: detectedShell,
                hostMounts: defaultHostMounts(),
                createdAt: Date(),
                lastBootedAt: nil,
                diskBytes: diskBytes,
                isInstalled: installed
            )

            containers.append(record)
            selectedContainerId = record.id
            persistContainers()

            operationProgress = 1.0
            statusMessage = "Installed \(finalName)"
            if !isRunning {
                runtimeState = .stopped
            } else if let activeId = activeContainerId {
                runtimeState = .running(containerId: activeId)
            }
            return record
        } catch {
            try? FileManager.default.removeItem(at: rootURL)
            lastError = error.localizedDescription
            statusMessage = nil
            if !isRunning {
                runtimeState = .failed(error.localizedDescription)
            }
            throw error
        }
    }

    func importOSArchive(
        from archiveURL: URL,
        name: String,
        distro: LCLinuxDistroID = .customArchive
    ) async throws -> LCLinuxContainerRecord {
        ensureLoaded()
        guard !isOperating else {
            throw LCLinuxError.operationInProgress
        }

        let accessing = archiveURL.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                archiveURL.stopAccessingSecurityScopedResource()
            }
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedName.isEmpty
            ? archiveURL.deletingPathExtension().lastPathComponent
            : trimmedName
        let containerId = UUID().uuidString
        let rootURL = containerRootURL(for: containerId)
        let hostname = Self.sanitizedHostname(from: finalName)

        isOperating = true
        lastError = nil
        operationProgress = 0.05
        let importMessage = "Importing Linux archive…"
        statusMessage = importMessage
        runtimeState = .provisioning(importMessage, 0.05)

        defer {
            isOperating = false
        }

        do {
            let builder = try LinuxRootImageBuilder(root: rootURL)
            do {
                _ = try await builder.addImageArchive(at: archiveURL) { fraction in
                    let overall = min(0.05 + fraction * 0.88, 0.93)
                    Task { @MainActor [weak self] in
                        self?.operationProgress = overall
                        self?.runtimeState = .provisioning(importMessage, overall)
                    }
                }
            } catch let error as CancellationError {
                throw error
            } catch let ociError as OCIError where {
                switch ociError {
                case .platformUnavailable, .multipleImages, .digestMismatch:
                    return true
                default:
                    return false
                }
            }() {
                throw ociError
            } catch {
                try await builder.add(LinuxRootImage.archive(at: archiveURL)) { fraction in
                    let overall = min(0.05 + fraction * 0.88, 0.93)
                    Task { @MainActor [weak self] in
                        self?.operationProgress = overall
                        self?.runtimeState = .provisioning(importMessage, overall)
                    }
                }
            }

            try Self.writeBaseGuestConfiguration(builder: builder, hostname: hostname)
            try await builder.finish()

            let detectedShell = Self.detectDefaultShell(at: rootURL, fallback: distro.defaultShellPath)
            let record = LCLinuxContainerRecord(
                id: containerId,
                name: finalName,
                distro: distro,
                ociReference: archiveURL.lastPathComponent,
                softwarePreset: .minimal,
                memoryLimitMB: 1024,
                cpuCount: 2,
                defaultShell: detectedShell,
                hostMounts: defaultHostMounts(),
                createdAt: Date(),
                lastBootedAt: nil,
                diskBytes: Self.directorySize(at: rootURL),
                isInstalled: LinuxRootImage.isInstalled(at: rootURL)
            )

            containers.append(record)
            selectedContainerId = record.id
            persistContainers()

            operationProgress = 1.0
            statusMessage = "Imported \(finalName)"
            if !isRunning {
                runtimeState = .stopped
            } else if let activeId = activeContainerId {
                runtimeState = .running(containerId: activeId)
            }
            return record
        } catch {
            try? FileManager.default.removeItem(at: rootURL)
            lastError = error.localizedDescription
            statusMessage = nil
            if !isRunning {
                runtimeState = .failed(error.localizedDescription)
            }
            throw error
        }
    }

    func exportOSArchive(containerId: String) async throws -> URL {
        ensureLoaded()
        guard !isOperating else {
            throw LCLinuxError.operationInProgress
        }
        guard let record = containers.first(where: { $0.id == containerId }) else {
            throw LCLinuxError.containerNotFound(containerId)
        }
        let rootURL = containerRootURL(for: containerId)
        guard LinuxRootImage.isInstalled(at: rootURL) else {
            throw LCLinuxError.containerNotInstalled(record.name)
        }

        // Scrub live GitHub token profile file & cleanly stop if this container is currently running
        if activeContainerId == containerId, let rt = runtime {
            try? await rt.fileSystem.removeFile("/etc/profile.d/livecontainer-github.sh")
            await stopOS()
        }

        isOperating = true
        lastError = nil
        operationProgress = 0
        statusMessage = "Exporting \(record.name)…"
        defer {
            isOperating = false
        }

        let exportsDir = LCPath.linuxSharedPath.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportsDir, withIntermediateDirectories: true)

        let slug = Self.sanitizedHostname(from: record.name)
        let timestamp = Int(Date().timeIntervalSince1970)
        let destinationURL = exportsDir.appendingPathComponent("\(slug)-\(timestamp).tar.gz")
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try? FileManager.default.removeItem(at: destinationURL)
        }

        do {
            try await LinuxRootImage.export(from: rootURL, to: destinationURL) { fraction in
                Task { @MainActor [weak self] in
                    self?.operationProgress = fraction
                    self?.statusMessage = "Exporting \(record.name)… (\(Int((fraction * 100).rounded()))%)"
                }
            }
            operationProgress = 1.0
            statusMessage = "Exported \(destinationURL.lastPathComponent)"
            return destinationURL
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            lastError = error.localizedDescription
            statusMessage = nil
            throw error
        }
    }

    func deleteOS(containerId: String) async throws {
        ensureLoaded()
        guard let index = containers.firstIndex(where: { $0.id == containerId }) else {
            throw LCLinuxError.containerNotFound(containerId)
        }

        if activeContainerId == containerId {
            await stopOS()
        }

        let rootURL = containerRootURL(for: containerId)
        if FileManager.default.fileExists(atPath: rootURL.path) {
            try FileManager.default.removeItem(at: rootURL)
        }

        containers.remove(at: index)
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
        containers[index] = record
        persistContainers()
    }

    // MARK: - Boot, Stop, Restart & Memory Reclamation

    func startOS(containerId: String? = nil) async throws {
        ensureLoaded()

        let resolvedId = containerId ?? selectedContainerId ?? containers.first?.id
        guard let targetId = resolvedId else {
            throw LCLinuxError.noContainerConfigured
        }
        guard let recordIndex = containers.firstIndex(where: { $0.id == targetId }) else {
            throw LCLinuxError.containerNotFound(targetId)
        }

        if isRunning, activeContainerId == targetId {
            return
        }
        if isRunning {
            await stopOS()
        }

        let record = containers[recordIndex]
        let rootURL = containerRootURL(for: record.id)
        guard LinuxRootImage.isInstalled(at: rootURL) else {
            throw LCLinuxError.containerNotInstalled(record.name)
        }

        lastError = nil
        selectedContainerId = record.id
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
        let forwardingMap = Dictionary(uniqueKeysWithValues: forwardedPorts.map { ($0, true) })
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

        do {
            let bootedRuntime = try await LinuxRuntime.boot(configuration) { rt in
                try? await rt.fileSystem.createDirectory("/tmp", permissions: 0o1777, withIntermediateDirectories: true)
                try? await rt.fileSystem.createDirectory("/mnt", permissions: 0o755, withIntermediateDirectories: true)
                for mount in enabledMounts {
                    let hostURL = URL(fileURLWithPath: mount.hostPath, isDirectory: true)
                    try? await rt.fileSystem.createDirectory(mount.guestPath, permissions: 0o755, withIntermediateDirectories: true)
                    try? await rt.mount(hostURL, at: mount.guestPath, readOnly: mount.readOnly)
                }
            }

            try? await bootedRuntime.waitReady(timeout: 20)

            bootedRuntime.observeNetworkStatus { [weak self] in
                Task { @MainActor [weak self] in
                    self?.refreshNetworkStatus()
                }
            }

            runtime = bootedRuntime
            activeContainerId = record.id
            networkStatus = bootedRuntime.networkStatus

            // Sync GitHub credentials & git credential helper into the booted guest
            await LCLinuxGitHubService.shared.configureGuestGitHubEnvironment(on: bootedRuntime)

            // First-boot software preset provisioning
            await runFirstBootProvisioningIfNeeded(record: record, runtime: bootedRuntime)

            if let idx = containers.firstIndex(where: { $0.id == record.id }) {
                containers[idx].lastBootedAt = Date()
                containers[idx].diskBytes = Self.directorySize(at: rootURL)
                containers[idx].isInstalled = true
                persistContainers()
            }

            runtimeState = .running(containerId: record.id)
            statusMessage = "\(record.name) running"
        } catch {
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
        guard runtime != nil || isRunning else {
            runtimeState = .stopped
            activeContainerId = nil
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
            await Task.detached(priority: .userInitiated) {
                activeRuntime.shutdown()
            }.value
        }

        runtimeState = .stopped
        statusMessage = nil
    }

    func restartOS() async throws {
        let targetId = activeContainerId ?? selectedContainerId ?? containers.first?.id
        await stopOS()
        try await startOS(containerId: targetId)
    }

    func reclaimMemory() {
        runtime?.reclaimMemory()
    }

    func syncGitHubEnvironmentIfRunning() async {
        guard let rt = runtime, isRunning else { return }
        await LCLinuxGitHubService.shared.configureGuestGitHubEnvironment(on: rt)
    }

    // MARK: - Interactive Terminal Sessions

    func createSession(
        title: String? = nil,
        workingDirectory: String? = nil,
        initialCommand: String? = nil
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
        let terminal = try rt.makeTerminal(size: LinuxTerminal.Size(columns: 80, rows: 24))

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

        return try await execOnRuntime(
            rt,
            command: command,
            workingDirectory: workingDirectory,
            timeoutSeconds: timeoutSeconds
        )
    }

    // MARK: - Guest File System API

    func listGuestDirectory(
        path: String,
        containerId: String? = nil
    ) async throws -> [LCLinuxGuestFileEntry] {
        let normalized = Self.normalizeGuestPath(path)
        let quotedDir = Self.shellSingleQuote(normalized)
        let script = """
        dir=\(quotedDir)
        [ -d "$dir" ] || { echo "Not a directory: $dir" >&2; exit 20; }
        has_stat=0
        command -v stat >/dev/null 2>&1 && has_stat=1
        prefix="${dir%/}"
        for p in "$prefix"/* "$prefix"/.[!.]* "$prefix"/..?*; do
          [ -e "$p" ] || [ -L "$p" ] || continue
          name="${p##*/}"
          is_sym=0; [ -L "$p" ] && is_sym=1
          is_dir=0; [ -d "$p" ] && is_dir=1
          if [ "$has_stat" = "1" ]; then
            meta=$(stat -c '%s|%Y|%A' "$p" 2>/dev/null || echo '0|0|----------')
          else
            meta='0|0|----------'
          fi
          printf '%s\\t%s\\t%s\\t%s\\n' "$is_dir" "$is_sym" "$meta" "$name"
        done
        """

        let result = try await exec(command: script, workingDirectory: "/", timeoutSeconds: 30, containerId: containerId)
        guard result.succeeded else {
            throw LCLinuxError.guestCommandFailed(command: "list \(normalized)", exitCode: result.exitCode, stderr: result.stderr)
        }

        var entries: [LCLinuxGuestFileEntry] = []
        for rawLine in result.stdout.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = rawLine.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count == 4 else { continue }
            let isDir = parts[0] == "1"
            let isSym = parts[1] == "1"
            let metaParts = parts[2].split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            let sizeBytes = metaParts.count > 0 ? (Int64(metaParts[0]) ?? 0) : 0
            let mtimeEpoch = metaParts.count > 1 ? (TimeInterval(metaParts[1]) ?? 0) : 0
            let permissions = metaParts.count > 2 ? String(metaParts[2]) : ""
            let name = String(parts[3])
            guard !name.isEmpty, name != ".", name != ".." else { continue }

            let fullPath = normalized == "/" ? "/\(name)" : "\(normalized)/\(name)"
            let modifiedDate: Date? = mtimeEpoch > 0 ? Date(timeIntervalSince1970: mtimeEpoch) : nil

            entries.append(LCLinuxGuestFileEntry(
                name: name,
                path: fullPath,
                isDirectory: isDir,
                isSymlink: isSym,
                sizeBytes: sizeBytes,
                permissions: permissions,
                modifiedDate: modifiedDate
            ))
        }

        entries.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return entries
    }

    func readGuestFile(
        path: String,
        maxBytes: Int = 512_000,
        containerId: String? = nil
    ) async throws -> Data {
        let rt = try await ensureRunningRuntime(containerId: containerId)
        let normalized = Self.normalizeGuestPath(path)
        let data = try await rt.fileSystem.contents(of: normalized)
        if maxBytes > 0 && data.count > maxBytes {
            return Data(data.prefix(maxBytes))
        }
        return data
    }

    func writeGuestFile(
        path: String,
        data: Data,
        permissions: UInt32 = 0o644,
        containerId: String? = nil
    ) async throws {
        let rt = try await ensureRunningRuntime(containerId: containerId)
        let normalized = Self.normalizeGuestPath(path)
        let parent = (normalized as NSString).deletingLastPathComponent
        if !parent.isEmpty && parent != "/" {
            try? await rt.fileSystem.createDirectory(parent, permissions: 0o755, withIntermediateDirectories: true)
        }
        try await rt.fileSystem.writeFile(normalized, contents: data, permissions: permissions)
    }

    func createGuestDirectory(
        path: String,
        containerId: String? = nil
    ) async throws {
        let rt = try await ensureRunningRuntime(containerId: containerId)
        let normalized = Self.normalizeGuestPath(path)
        try await rt.fileSystem.createDirectory(normalized, permissions: 0o755, withIntermediateDirectories: true)
    }

    func deleteGuestPath(
        path: String,
        containerId: String? = nil
    ) async throws {
        let rt = try await ensureRunningRuntime(containerId: containerId)
        let normalized = Self.normalizeGuestPath(path)
        guard normalized != "/" else {
            throw LCLinuxError.guestCommandFailed(command: "rm /", exitCode: 1, stderr: "Refusing to delete root directory '/'.")
        }
        do {
            try await rt.fileSystem.removeFile(normalized)
        } catch {
            let result = try await execOnRuntime(
                rt,
                command: "rm -rf -- \(Self.shellSingleQuote(normalized))",
                workingDirectory: "/",
                timeoutSeconds: 30
            )
            guard result.succeeded else {
                throw LCLinuxError.guestCommandFailed(command: "rm -rf \(normalized)", exitCode: result.exitCode, stderr: result.stderr)
            }
        }
    }

    func renameGuestPath(
        from oldPath: String,
        to newPath: String,
        containerId: String? = nil
    ) async throws {
        let rt = try await ensureRunningRuntime(containerId: containerId)
        let normalizedOld = Self.normalizeGuestPath(oldPath)
        let normalizedNew = Self.normalizeGuestPath(newPath)
        let result = try await execOnRuntime(
            rt,
            command: "mv -- \(Self.shellSingleQuote(normalizedOld)) \(Self.shellSingleQuote(normalizedNew))",
            workingDirectory: "/",
            timeoutSeconds: 30
        )
        guard result.succeeded else {
            throw LCLinuxError.guestCommandFailed(command: "mv \(normalizedOld) \(normalizedNew)", exitCode: result.exitCode, stderr: result.stderr)
        }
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
        proto: LinuxPort.TransportProtocol,
        enabled: Bool
    ) throws {
        ensureLoaded()
        let linuxPort = LinuxPort(proto, port)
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
            rt.setForwarding(linuxPort, enabled: enabled)
            networkStatus = rt.networkStatus
        }
    }

    // MARK: - Private Runtime Helpers

    private func ensureRunningRuntime(containerId: String?) async throws -> LinuxRuntime {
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

    private func execOnRuntime(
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

        try? await rt.fileSystem.createDirectory(execDir, permissions: 0o777, withIntermediateDirectories: true)
        try await rt.fileSystem.writeFile(cmdScriptPath, contents: Data((command + "\n").utf8), permissions: 0o700)

        let runnerScript = """
        #!/bin/sh
        exec >\(Self.shellSingleQuote(stdoutPath)) 2>\(Self.shellSingleQuote(stderrPath))
        if [ -r /etc/profile.d/livecontainer-github.sh ]; then
          . /etc/profile.d/livecontainer-github.sh
        fi
        /bin/sh \(Self.shellSingleQuote(cmdScriptPath))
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

        let stdoutData = (try? await rt.fileSystem.contents(of: stdoutPath)) ?? Data()
        let stderrData = (try? await rt.fileSystem.contents(of: stderrPath)) ?? Data()

        try? await rt.fileSystem.removeFile(cmdScriptPath)
        try? await rt.fileSystem.removeFile(runScriptPath)
        try? await rt.fileSystem.removeFile(stdoutPath)
        try? await rt.fileSystem.removeFile(stderrPath)

        let duration = Date().timeIntervalSince(start)
        let stdout = String(decoding: stdoutData, as: UTF8.self)
        let stderr = String(decoding: stderrData, as: UTF8.self)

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
            signal = outcome.timedOut ? LinuxSignal.kill.rawValue : nil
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

    private func waitForProcess(
        _ process: LinuxProcess,
        timeoutSeconds: Double
    ) async -> (termination: LinuxProcess.Termination?, timedOut: Bool) {
        let clampedTimeout = max(timeoutSeconds, 0.5)
        return await withTaskGroup(of: (LinuxProcess.Termination?, Bool).self) { group in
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

    private func runFirstBootProvisioningIfNeeded(
        record: LCLinuxContainerRecord,
        runtime rt: LinuxRuntime
    ) async {
        guard let provisioningCommand = record.softwarePreset.provisioningCommand(for: record.distro) else {
            return
        }
        if (try? await rt.fileSystem.stat(Self.presetProvisionedMarkerPath)) != nil {
            return
        }

        let message = "Installing \(record.softwarePreset.displayName) packages…"
        runtimeState = .provisioning(message, 0.5)
        statusMessage = message

        do {
            let result = try await execOnRuntime(
                rt,
                command: provisioningCommand,
                workingDirectory: "/root",
                timeoutSeconds: 300
            )
            if result.succeeded {
                try? await rt.fileSystem.writeFile(
                    Self.presetProvisionedMarkerPath,
                    contents: Data("\(record.softwarePreset.rawValue)\n".utf8),
                    permissions: 0o644
                )
                statusMessage = "\(record.softwarePreset.displayName) ready"
            } else {
                let tail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                lastError = "First-boot package install exited \(result.exitCode)\(tail.isEmpty ? "" : ": \(tail.suffix(200))")"
            }
        } catch {
            lastError = "First-boot package install failed: \(error.localizedDescription)"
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
        networkStatus = runtime?.networkStatus
    }

    // MARK: - Disk & Config Helpers

    private func ensureWorkspaceDirectories() {
        let fm = FileManager.default
        let dirs = [
            workspaceRootURL,
            containersDirectoryURL,
            fontsDirectoryURL,
            LCPath.linuxSharedPath,
            LCPath.studioProjectsPath
        ]
        for dir in dirs where !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    private func loadContainers() {
        guard let data = try? Data(contentsOf: containersFileURL),
              var decoded = try? JSONDecoder().decode([LCLinuxContainerRecord].self, from: data) else {
            containers = []
            return
        }
        for i in decoded.indices {
            let rootURL = containerRootURL(for: decoded[i].id)
            decoded[i].isInstalled = LinuxRootImage.isInstalled(at: rootURL)
            decoded[i].diskBytes = Self.directorySize(at: rootURL)
            if decoded[i].hostMounts.isEmpty {
                decoded[i].hostMounts = defaultHostMounts()
            }
        }
        containers = decoded
    }

    private func persistContainers() {
        ensureWorkspaceDirectories()
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(containers)
            try data.write(to: containersFileURL, options: .atomic)
        } catch {
            lastError = "Failed to save Linux systems: \(error.localizedDescription)"
        }
    }

    private func loadPreferences() {
        guard let data = try? Data(contentsOf: preferencesFileURL),
              let decoded = try? JSONDecoder().decode(LCLinuxTerminalPreferences.self, from: data) else {
            preferences = .defaultPreferences
            return
        }
        preferences = decoded
    }

    private func loadForwardedPorts() {
        guard let data = try? Data(contentsOf: portsFileURL),
              let decoded = try? JSONDecoder().decode([LinuxPort].self, from: data) else {
            forwardedPorts = []
            return
        }
        forwardedPorts = decoded
    }

    private func persistForwardedPorts() {
        ensureWorkspaceDirectories()
        if let data = try? JSONEncoder().encode(forwardedPorts) {
            try? data.write(to: portsFileURL, options: .atomic)
        }
    }

    private func loadAndRegisterSavedFonts() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: fontsDirectoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        var families = Set<String>()
        for fileURL in files {
            let ext = fileURL.pathExtension.lowercased()
            guard ext == "ttf" || ext == "otf" || ext == "ttc" else { continue }
            if let family = try? registerFontFile(at: fileURL) {
                families.insert(family)
            }
        }
        customFontFamilies = families.sorted()
    }

    private func registerFontFile(at url: URL) throws -> String? {
        var cfError: Unmanaged<CFError>?
        let registered = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &cfError)
        if !registered, let error = cfError?.takeRetainedValue() {
            let nsError = error as Error as NSError
            // kCTFontManagerErrorAlreadyRegistered == 105
            if nsError.code != 105 {
                throw LCLinuxError.fontRegistrationFailed(nsError.localizedDescription)
            }
        }
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let first = descriptors.first,
              let familyName = CTFontDescriptorCopyAttribute(first, kCTFontFamilyNameAttribute) as? String,
              !familyName.isEmpty else {
            return nil
        }
        return familyName
    }

    private static func writeBaseGuestConfiguration(
        builder: LinuxRootImageBuilder,
        hostname: String
    ) throws {
        try? builder.remove("/etc/resolv.conf")
        try builder.write(
            Data("nameserver 1.1.1.1\nnameserver 8.8.8.8\n".utf8),
            to: "/etc/resolv.conf",
            permissions: 0o644
        )
        try? builder.remove("/etc/hostname")
        try builder.write(
            Data("\(hostname)\n".utf8),
            to: "/etc/hostname",
            permissions: 0o644
        )
        try? builder.remove("/etc/hosts")
        try builder.write(
            Data("127.0.0.1 localhost \(hostname)\n::1 localhost ip6-localhost ip6-loopback\n".utf8),
            to: "/etc/hosts",
            permissions: 0o644
        )
    }

    private static func detectDefaultShell(at rootURL: URL, fallback: String) -> String {
        if let passwdData = try? LinuxRootImage.contents(of: "/etc/passwd", at: rootURL),
           let passwd = String(data: passwdData, encoding: .utf8) {
            for line in passwd.split(separator: "\n") {
                let fields = line.split(separator: ":", omittingEmptySubsequences: false)
                if fields.count >= 7 && fields[0] == "root" {
                    let shell = String(fields[6]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !shell.isEmpty && !shell.hasSuffix("nologin") && !shell.hasSuffix("false") {
                        return shell
                    }
                }
            }
        }
        return fallback
    }

    private static func sanitizedHostname(from name: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        let lower = name.lowercased().replacingOccurrences(of: " ", with: "-")
        let filtered = String(lower.unicodeScalars.filter { allowed.contains($0) })
        let trimmed = filtered.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "livecontainer-linux" : String(trimmed.prefix(48))
    }

    private static func normalizeGuestPath(_ path: String) -> String {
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

    private static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private static func fileSize(at url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path),
              let enumerator = fm.enumerator(
                at: url,
                includingPropertiesForKeys: [.fileSizeKey, .totalFileAllocatedSizeKey],
                options: [],
                errorHandler: nil
              ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey]) else {
                continue
            }
            if let allocated = values.totalFileAllocatedSize {
                total += Int64(allocated)
            } else if let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}
