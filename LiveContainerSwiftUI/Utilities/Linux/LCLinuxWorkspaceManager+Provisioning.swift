//
//  LCLinuxWorkspaceManager+Provisioning.swift
//  LiveContainerSwiftUI
//
//  OCI image installation, archive import/export, base guest configuration,
//  and first-boot software preset bootstrapping.
//

import Foundation
import SwiptermKit

extension LCLinuxWorkspaceManager {

    // MARK: - OS Creation, Import & Export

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

        // Keep the OS install alive if the app is backgrounded mid-download.
        let backgroundGuard = LCBackgroundTaskGuard(name: "LCLinuxInstallOS")

        let containerId = UUID().uuidString
        let rootURL = containerRootURL(for: containerId)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lc-oci-\(containerId)", isDirectory: true)

        setIsOperating(true)
        let opGen = operationGeneration
        lastError = nil
        setOperationProgress(0)
        setRuntimeState(.provisioning("Resolving \(parsedReference.description)…", 0.02))
        setStatusMessage("Resolving \(parsedReference.description)…")

        defer {
            backgroundGuard.end()
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: tempDir)
            }
            setIsOperating(false)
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
                guard operationGeneration == opGen else { throw CancellationError() }
                let layerURL = tempDir.appendingPathComponent("layer-\(index).tar")
                let baseDownloaded = downloadedBytes
                let layerLabel = "Downloading layer \(index + 1)/\(layers.count)…"
                setStatusMessage(layerLabel)

                try await registryClient.download(layer, of: parsedReference, to: layerURL) { [weak self] bytesWritten, _ in
                    let combined = Double(baseDownloaded + bytesWritten) / Double(totalLayerBytes)
                    let overall = min(0.05 + combined * 0.60, 0.65)
                    Task { @MainActor [weak self] in
                        self?.setOperationProgress(overall)
                        self?.setRuntimeState(.provisioning(layerLabel, overall))
                    }
                }

                let actualSize = Self.fileSize(at: layerURL)
                let reportedSize = max(layer.size, actualSize)
                downloadedBytes += reportedSize
                rootLayers.append(LinuxRootLayer(url: layerURL, size: reportedSize))
            }

            let buildMessage = "Building Linux root filesystem…"
            setStatusMessage(buildMessage)
            setOperationProgress(0.68)
            setRuntimeState(.provisioning(buildMessage, 0.68))

            let hostname = Self.sanitizedHostname(from: finalName)
            let builder = try LinuxRootImageBuilder(root: rootURL)
            try await builder.addLayers(rootLayers) { [weak self] fraction in
                let overall = min(0.68 + fraction * 0.27, 0.95)
                Task { @MainActor [weak self] in
                    self?.setOperationProgress(overall)
                    self?.setRuntimeState(.provisioning(buildMessage, overall))
                }
            }

            guard operationGeneration == opGen else { throw CancellationError() }
            try Self.writeBaseGuestConfiguration(builder: builder, hostname: hostname)
            try await builder.finish()
            guard operationGeneration == opGen else { throw CancellationError() }

            let detectedShell = Self.detectDefaultShell(at: rootURL, fallback: distro.defaultShellPath)
            let diskBytes = await Task.detached(priority: .utility) {
                Self.directorySize(at: rootURL)
            }.value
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

            setOperationProgress(1.0)
            setStatusMessage("Installed \(finalName)")
            if !isRunning {
                setRuntimeState(.stopped)
            } else if let activeId = activeContainerId {
                setRuntimeState(.running(containerId: activeId))
            }
            return record
        } catch {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: rootURL)
            }
            lastError = error.localizedDescription
            setStatusMessage(nil)
            if !isRunning {
                setRuntimeState(.failed(error.localizedDescription))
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

        let backgroundGuard = LCBackgroundTaskGuard(name: "LCLinuxImportArchive")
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

        setIsOperating(true)
        let opGen = operationGeneration
        lastError = nil
        setOperationProgress(0.05)
        let importMessage = "Importing Linux archive…"
        setStatusMessage(importMessage)
        setRuntimeState(.provisioning(importMessage, 0.05))

        defer {
            backgroundGuard.end()
            setIsOperating(false)
        }

        do {
            let builder = try LinuxRootImageBuilder(root: rootURL)
            do {
                _ = try await builder.addImageArchive(at: archiveURL) { [weak self] fraction in
                    let overall = min(0.05 + fraction * 0.88, 0.93)
                    Task { @MainActor [weak self] in
                        self?.setOperationProgress(overall)
                        self?.setRuntimeState(.provisioning(importMessage, overall))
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
                try await builder.add(LinuxRootImage.archive(at: archiveURL)) { [weak self] fraction in
                    let overall = min(0.05 + fraction * 0.88, 0.93)
                    Task { @MainActor [weak self] in
                        self?.setOperationProgress(overall)
                        self?.setRuntimeState(.provisioning(importMessage, overall))
                    }
                }
            }

            guard operationGeneration == opGen else { throw CancellationError() }
            try Self.writeBaseGuestConfiguration(builder: builder, hostname: hostname)
            try await builder.finish()
            guard operationGeneration == opGen else { throw CancellationError() }

            let detectedShell = Self.detectDefaultShell(at: rootURL, fallback: distro.defaultShellPath)
            let diskBytes = await Task.detached(priority: .utility) {
                Self.directorySize(at: rootURL)
            }.value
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
                diskBytes: diskBytes,
                isInstalled: LinuxRootImage.isInstalled(at: rootURL)
            )

            containers.append(record)
            selectedContainerId = record.id
            persistContainers()

            setOperationProgress(1.0)
            setStatusMessage("Imported \(finalName)")
            if !isRunning {
                setRuntimeState(.stopped)
            } else if let activeId = activeContainerId {
                setRuntimeState(.running(containerId: activeId))
            }
            return record
        } catch {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: rootURL)
            }
            lastError = error.localizedDescription
            setStatusMessage(nil)
            if !isRunning {
                setRuntimeState(.failed(error.localizedDescription))
            }
            throw error
        }
    }

    func exportOSArchive(containerId: String) async throws -> URL {
        ensureLoaded()
        guard !isOperating, !isTransitioning else {
            throw LCLinuxError.operationInProgress
        }
        guard let record = containers.first(where: { $0.id == containerId }) else {
            throw LCLinuxError.containerNotFound(containerId)
        }
        let rootURL = containerRootURL(for: containerId)
        guard LinuxRootImage.isInstalled(at: rootURL) else {
            throw LCLinuxError.containerNotInstalled(record.name)
        }

        let backgroundGuard = LCBackgroundTaskGuard(name: "LCLinuxExportArchive")
        setIsOperating(true)
        let opGen = operationGeneration
        lastError = nil
        setOperationProgress(0)
        setStatusMessage("Exporting \(record.name)…")
        defer {
            backgroundGuard.end()
            setIsOperating(false)
        }

        // Scrub live GitHub token profile file & cleanly stop if this container is currently running
        if activeContainerId == containerId, let rt = runtime {
            try? await rt.fileSystem.removeFile("/etc/profile.d/livecontainer-github.sh")
            await stopOS()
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
            try await LinuxRootImage.export(from: rootURL, to: destinationURL) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    self?.setOperationProgress(fraction)
                    self?.setStatusMessage("Exporting \(record.name)… (\(Int((fraction * 100).rounded()))%)")
                }
            }
            guard operationGeneration == opGen else { throw CancellationError() }
            setOperationProgress(1.0)
            setStatusMessage("Exported \(destinationURL.lastPathComponent)")
            return destinationURL
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            lastError = error.localizedDescription
            setStatusMessage(nil)
            throw error
        }
    }

    // MARK: - First-Boot Software Preset Bootstrap

    internal func runFirstBootProvisioningIfNeeded(
        record: LCLinuxContainerRecord,
        runtime rt: LinuxRuntime,
        generation: UInt64
    ) async {
        guard let provisioningCommand = record.softwarePreset.provisioningCommand(for: record.distro) else {
            return
        }
        if (try? await rt.fileSystem.stat(Self.presetProvisionedMarkerPath)) != nil {
            return
        }
        guard bootGeneration == generation else { return }

        let message = "Installing \(record.softwarePreset.displayName) packages…"
        setRuntimeState(.provisioning(message, 0.5))
        setStatusMessage(message)

        do {
            let result = try await execOnRuntime(
                rt,
                command: provisioningCommand,
                workingDirectory: "/root",
                timeoutSeconds: 300
            )
            guard bootGeneration == generation else { return }
            if result.succeeded {
                try? await rt.fileSystem.writeFile(
                    Self.presetProvisionedMarkerPath,
                    contents: Data("\(record.softwarePreset.rawValue)\n".utf8),
                    permissions: 0o644
                )
                setStatusMessage("\(record.softwarePreset.displayName) ready")
            } else {
                let tail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                let detail = "First-boot package install exited \(result.exitCode)\(tail.isEmpty ? "" : ": \(tail.suffix(200))")"
                lastError = detail
                LCLinuxAlertPresenter.shared.report(
                    title: "Linux Packages",
                    message: detail,
                    actions: [.init(title: "Retry on Next Boot", role: .default) {}]
                )
            }
        } catch {
            guard bootGeneration == generation else { return }
            lastError = "First-boot package install failed: \(error.localizedDescription)"
            LCLinuxAlertPresenter.shared.report(error, title: "Linux Packages", context: "First-boot package install failed")
        }
    }

    // MARK: - Base Guest Config Helpers

    nonisolated internal static func writeBaseGuestConfiguration(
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

    nonisolated internal static func detectDefaultShell(at rootURL: URL, fallback: String) -> String {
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

    nonisolated internal static func fileSize(at url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }
}
