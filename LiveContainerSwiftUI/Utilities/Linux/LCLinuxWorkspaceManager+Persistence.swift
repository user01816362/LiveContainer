//
//  LCLinuxWorkspaceManager+Persistence.swift
//  LiveContainerSwiftUI
//
//  Workspace directories, JSON persistence for containers/preferences/ports,
//  custom font registration, default host mounts, and off-main disk usage sizing.
//

import CoreText
import Foundation
import SwiptermKit

extension LCLinuxWorkspaceManager {

    // MARK: - Workspace Paths

    internal var workspaceRootURL: URL {
        LCPath.linuxWorkspacePath
    }

    internal var containersDirectoryURL: URL {
        workspaceRootURL.appendingPathComponent("Containers", isDirectory: true)
    }

    internal var fontsDirectoryURL: URL {
        workspaceRootURL.appendingPathComponent("Fonts", isDirectory: true)
    }

    internal var containersFileURL: URL {
        workspaceRootURL.appendingPathComponent("containers.json")
    }

    internal var preferencesFileURL: URL {
        workspaceRootURL.appendingPathComponent("preferences.json")
    }

    internal var portsFileURL: URL {
        workspaceRootURL.appendingPathComponent("ports.json")
    }

    // MARK: - Loading & Saving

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
            var updated = customFontFamilies
            updated.append(family)
            updated.sort()
            setCustomFontFamilies(updated)
        }
        return family
    }

    // MARK: - Internal Disk & Config Helpers

    internal func ensureWorkspaceDirectories() {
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

    internal func loadContainers() {
        guard let data = try? Data(contentsOf: containersFileURL),
              var decoded = try? JSONDecoder().decode([LCLinuxContainerRecord].self, from: data) else {
            containers = []
            return
        }
        for i in decoded.indices {
            let rootURL = containerRootURL(for: decoded[i].id)
            decoded[i].isInstalled = LinuxRootImage.isInstalled(at: rootURL)
            if decoded[i].hostMounts.isEmpty {
                decoded[i].hostMounts = defaultHostMounts()
            }
        }
        containers = decoded
        refreshContainerDiskUsageAsync()
    }

    internal func refreshContainerDiskUsageAsync(for containerId: String? = nil) {
        let targets: [(id: String, rootURL: URL)]
        if let containerId {
            targets = [(containerId, containerRootURL(for: containerId))]
        } else {
            targets = containers.map { ($0.id, containerRootURL(for: $0.id)) }
        }
        guard !targets.isEmpty else { return }

        Task.detached(priority: .utility) { [weak self] in
            var computedSizes: [String: Int64] = [:]
            computedSizes.reserveCapacity(targets.count)
            for target in targets {
                computedSizes[target.id] = LCLinuxWorkspaceManager.directorySize(at: target.rootURL)
            }
            let snapshot = computedSizes
            await MainActor.run {
                guard let self else { return }
                var changed = false
                for idx in self.containers.indices {
                    let id = self.containers[idx].id
                    if let newSize = snapshot[id], self.containers[idx].diskBytes != newSize {
                        self.containers[idx].diskBytes = newSize
                        changed = true
                    }
                }
                if changed {
                    self.persistContainers()
                }
            }
        }
    }

    internal func persistContainers() {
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

    internal func loadPreferences() {
        guard let data = try? Data(contentsOf: preferencesFileURL),
              let decoded = try? JSONDecoder().decode(LCLinuxTerminalPreferences.self, from: data) else {
            preferences = .defaultPreferences
            return
        }
        preferences = decoded
    }

    internal func loadForwardedPorts() {
        guard let data = try? Data(contentsOf: portsFileURL),
              let decoded = try? JSONDecoder().decode([ContainerPort].self, from: data) else {
            setForwardedPorts([])
            return
        }
        var seen = Set<ContainerPort>()
        var deduplicated: [ContainerPort] = []
        deduplicated.reserveCapacity(decoded.count)
        for port in decoded where seen.insert(port).inserted {
            deduplicated.append(port)
        }
        deduplicated.sort { lhs, rhs in
            if lhs.number != rhs.number {
                return lhs.number < rhs.number
            }
            return lhs.transportProtocol.rawValue < rhs.transportProtocol.rawValue
        }
        setForwardedPorts(deduplicated)
    }

    internal func persistForwardedPorts() {
        ensureWorkspaceDirectories()
        if let data = try? JSONEncoder().encode(forwardedPorts) {
            try? data.write(to: portsFileURL, options: .atomic)
        }
    }

    internal func loadAndRegisterSavedFonts() {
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
        setCustomFontFamilies(families.sorted())
    }

    internal func registerFontFile(at url: URL) throws -> String? {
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

    nonisolated internal static func directorySize(at url: URL) -> Int64 {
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
