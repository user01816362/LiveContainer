//
//  LCModuleInstallService.swift
//  LiveContainerSwiftUI
//
//  Off-main installation pipeline shared across manual module imports, URL downloads,
//  and installed-app binary extraction. Copies payloads safely, patches rpaths and
//  Substrate/sibling Mach-O load commands on both `.dylib` and `.framework` binaries,
//  signs with surfaced error diagnostics, and notifies listeners.
//

import Foundation

enum LCModuleInstallService {
    nonisolated static let modulesNotificationName = Notification.Name("LC.ModuleManagementDidChange")
    private nonisolated static let globalModulesRPath = "@executable_path/../../Modules"
    private nonisolated static let loaderRPath = "@loader_path"
    private nonisolated static let parentLoaderRPath = "@loader_path/.."

    /// Runs off-main inspection and staging of selected files/archives into a managed session.
    static func inspectSources(
        _ urls: [URL],
        destinationFolder: URL,
        displayNameOverrides: [URL: String] = [:],
        progressHandler: (@Sendable (LCModuleImportProgress) -> Void)? = nil
    ) async throws -> LCModuleInspectionSession {
        try await lcRunOffMain {
            try LCModuleArchiveUnpacker.inspectAndStageSources(
                urls,
                destinationFolder: destinationFolder,
                displayNameOverrides: displayNameOverrides,
                progressHandler: progressHandler
            )
        }
    }

    /// Installs user-selected payloads from `session` into `destinationFolder`, patches
    /// Mach-O rpaths and load paths across both `.dylib` and `.framework` binaries,
    /// codesigns via `LCUtils.signFiles`, and posts `LC.ModuleManagementDidChange`.
    static func installSelectedPayloads(
        from session: LCModuleInspectionSession,
        selectedIDs: Set<UUID>,
        destinationFolder: URL,
        conflictPolicy: LCModuleConflictPolicy = .overwrite,
        progressHandler: (@Sendable (LCModuleImportProgress) -> Void)? = nil
    ) async throws -> LCModuleImportResult {
        let selectedPayloads = session.payloads.filter { selectedIDs.contains($0.id) }
        guard !selectedPayloads.isEmpty else {
            throw "No module payloads were selected for installation."
        }

        let installOutcome = try await lcRunOffMain { () -> (installedURLs: [URL], installedNames: [String], skippedNames: [String], warnings: [String]) in
            let fm = FileManager.default
            try fm.createDirectory(at: destinationFolder, withIntermediateDirectories: true)

            var installedURLs: [URL] = []
            var installedNames: [String] = []
            var skippedNames: [String] = []
            var warnings: [String] = session.warnings

            let total = Double(max(selectedPayloads.count, 1))
            for (index, payload) in selectedPayloads.enumerated() {
                try Task.checkCancellation()
                progressHandler?(LCModuleImportProgress(
                    fraction: 0.10 + (Double(index) / total) * 0.45,
                    status: "Copying \(payload.fileName)…"
                ))

                if LCModuleArchiveUnpacker.protectedModuleNames.contains(payload.fileName.lowercased()) {
                    skippedNames.append(payload.fileName)
                    warnings.append("Skipped protected LiveContainer system file '\(payload.fileName)'.")
                    continue
                }

                let proposedURL = destinationFolder.appendingPathComponent(
                    payload.fileName,
                    isDirectory: payload.kind != .dylib
                )
                guard let resolvedDestURL = resolveDestinationURL(
                    proposedURL: proposedURL,
                    isDirectory: payload.kind != .dylib,
                    policy: conflictPolicy,
                    fileManager: fm
                ) else {
                    skippedNames.append(payload.fileName)
                    continue
                }

                if fm.fileExists(atPath: resolvedDestURL.path) {
                    try fm.removeItem(at: resolvedDestURL)
                }
                try fm.copyItem(at: payload.stagedURL, to: resolvedDestURL)

                if payload.kind == .dylib || payload.kind == .framework {
                    installedURLs.append(resolvedDestURL)
                }
                installedNames.append(resolvedDestURL.lastPathComponent)
            }

            if !installedURLs.isEmpty {
                progressHandler?(LCModuleImportProgress(
                    fraction: 0.62,
                    status: "Patching Mach-O rpaths & dependencies…"
                ))
                let patchWarnings = try patchInstalledMachOs(at: installedURLs)
                warnings.append(contentsOf: patchWarnings)
            }

            return (installedURLs, installedNames, skippedNames, warnings)
        }

        var signingWarning: String?
        if !installOutcome.installedURLs.isEmpty {
            progressHandler?(LCModuleImportProgress(fraction: 0.82, status: "Code signing modules…"))
            do {
                try await signInstalledPayloads(at: installOutcome.installedURLs)
            } catch {
                signingWarning = "Modules were imported, but code signing failed: \(error.localizedDescription)"
            }
        }

        progressHandler?(LCModuleImportProgress(fraction: 1.0, status: "Done"))
        await MainActor.run {
            NotificationCenter.default.post(name: modulesNotificationName, object: nil)
        }

        return LCModuleImportResult(
            installedNames: installOutcome.installedNames,
            skippedNames: installOutcome.skippedNames,
            warnings: installOutcome.warnings,
            signingWarning: signingWarning
        )
    }

    /// Automatic end-to-end installer used for URL-downloaded module archives/binaries.
    static func installDownloadedModule(
        at localFileURL: URL,
        resolvedFileName: String,
        destinationFolder: URL,
        progressHandler: (@Sendable (LCModuleImportProgress) -> Void)? = nil
    ) async throws -> LCModuleImportResult {
        let session = try await inspectSources(
            [localFileURL],
            destinationFolder: destinationFolder,
            displayNameOverrides: [localFileURL: resolvedFileName],
            progressHandler: { prog in
                progressHandler?(LCModuleImportProgress(fraction: prog.fraction * 0.50, status: prog.status))
            }
        )
        defer { session.cleanup() }

        var chosenIDs = session.defaultSelectedIDs
        if chosenIDs.isEmpty {
            chosenIDs = Set(
                session.payloads
                    .filter { !$0.isProtectedCollision && ($0.kind == .dylib || $0.kind == .framework) && ($0.compatibility?.isMachOValid ?? true) }
                    .map(\.id)
            )
        }
        guard !chosenIDs.isEmpty else {
            throw session.warnings.first ?? "No installable .dylib or .framework found inside \(resolvedFileName)."
        }

        return try await installSelectedPayloads(
            from: session,
            selectedIDs: chosenIDs,
            destinationFolder: destinationFolder,
            conflictPolicy: .overwrite,
            progressHandler: { prog in
                progressHandler?(LCModuleImportProgress(fraction: 0.50 + prog.fraction * 0.50, status: prog.status))
            }
        )
    }

    /// Patches, codesigns, and publishes binaries copied from an installed app into Modules.
    static func patchAndSignCopiedModules(
        at copiedURLs: [URL],
        in destinationFolder: URL
    ) async throws -> [String] {
        _ = destinationFolder
        let warnings = try await lcRunOffMain {
            try patchInstalledMachOs(at: copiedURLs)
        }
        try await signInstalledPayloads(at: copiedURLs)
        await MainActor.run {
            NotificationCenter.default.post(name: modulesNotificationName, object: nil)
        }
        return warnings
    }

    /// Signs only the newly installed `.dylib` / `.framework` executables via `LCUtils.signFiles(with:)`
    /// without re-scanning unrelated modules already present in the destination folder.
    private static func signInstalledPayloads(at installedURLs: [URL]) async throws {
        guard LCSharedUtils.certificatePassword() != nil, !installedURLs.isEmpty else {
            return
        }

        let filesToSign: [URL] = try await lcRunOffMain {
            var targets: [URL] = []
            var seenPaths = Set<String>()

            for url in installedURLs {
                try Task.checkCancellation()
                let ext = url.pathExtension.lowercased()
                let execURL: URL?
                if ext == "framework" {
                    execURL = LCBoundedFileReader.resolveMachOExecutableURL(for: url) ?? Bundle(url: url)?.executableURL
                } else if ext == "dylib" {
                    execURL = url
                } else {
                    execURL = nil
                }

                guard let execURL else { continue }
                let resolvedPath = execURL.standardizedFileURL.path
                if seenPaths.insert(resolvedPath).inserted &&
                   !checkCodeSignature((resolvedPath as NSString).utf8String) {
                    targets.append(execURL)
                }
            }

            for fileURL in targets {
                try Task.checkCancellation()
                LCPatchMachOFixupARM64eSlice((fileURL.path as NSString).utf8String)
            }
            return targets
        }

        guard !filesToSign.isEmpty else {
            return
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            _ = LCUtils.signFiles(with: filesToSign) { success, error in
                if success {
                    continuation.resume()
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    // MARK: - Mach-O Patching Helpers

    private nonisolated static func resolveDestinationURL(
        proposedURL: URL,
        isDirectory: Bool,
        policy: LCModuleConflictPolicy,
        fileManager fm: FileManager
    ) -> URL? {
        guard fm.fileExists(atPath: proposedURL.path) else {
            return proposedURL
        }
        switch policy {
        case .overwrite:
            return proposedURL
        case .skip:
            return nil
        case .keepBoth:
            let ext = proposedURL.pathExtension
            let base = proposedURL.deletingPathExtension().lastPathComponent
            let parent = proposedURL.deletingLastPathComponent()
            var index = 2
            while true {
                let candidateName = ext.isEmpty ? "\(base)-\(index)" : "\(base)-\(index).\(ext)"
                let candidateURL = parent.appendingPathComponent(candidateName, isDirectory: isDirectory)
                if !fm.fileExists(atPath: candidateURL.path) {
                    return candidateURL
                }
                index += 1
            }
        }
    }

    /// Ensures coherent rpaths, Substrate alias remaps, sibling load path rewrites,
    /// and `@rpath` install IDs across every installed `.dylib` and `.framework` executable.
    private nonisolated static func patchInstalledMachOs(at installedURLs: [URL]) throws -> [String] {
        var warnings: [String] = []

        // Build lookup table for sibling dylibs/frameworks installed alongside each other.
        var siblingRelativePathsByComponent: [String: String] = [:]
        var targetEntries: [(bundleOrFileURL: URL, execURL: URL, installID: String, isFramework: Bool)] = []

        for url in installedURLs {
            try Task.checkCancellation()
            let ext = url.pathExtension.lowercased()
            if ext == "framework" {
                guard let execURL = LCBoundedFileReader.resolveMachOExecutableURL(for: url) else {
                    warnings.append("Framework '\(url.lastPathComponent)' has no readable executable.")
                    continue
                }
                let relativeTarget = "\(url.lastPathComponent)/\(execURL.lastPathComponent)"
                siblingRelativePathsByComponent[url.lastPathComponent] = relativeTarget
                let id = "@rpath/\(relativeTarget)"
                targetEntries.append((url, execURL, id, true))
            } else if ext == "dylib" {
                let fileName = url.lastPathComponent
                siblingRelativePathsByComponent[fileName] = fileName
                let id = "@rpath/\(fileName)"
                targetEntries.append((url, url, id, false))
            }
        }

        for entry in targetEntries {
            try Task.checkCancellation()
            let path = entry.execURL.path
            guard LCBoundedFileReader.isMachOFile(at: entry.execURL) else {
                continue
            }

            if let err = LCMachOEnsureRPathAtPath(path, globalModulesRPath) {
                warnings.append("rpath patch warning on \(entry.execURL.lastPathComponent): \(err)")
            }
            if let err = LCMachOEnsureRPathAtPath(path, loaderRPath) {
                warnings.append("@loader_path warning on \(entry.execURL.lastPathComponent): \(err)")
            }
            if entry.isFramework, let err = LCMachOEnsureRPathAtPath(path, parentLoaderRPath) {
                warnings.append("@loader_path/.. warning on \(entry.execURL.lastPathComponent): \(err)")
            }

            let siblingPrefix = entry.isFramework ? "\(parentLoaderRPath)/" : "\(loaderRPath)/"

            if let ctx = try? LCMachOParser.parseSliceContext(at: entry.execURL) {
                for dep in ctx.overview.dylibs {
                    if dep.kind == .id {
                        if dep.path.hasPrefix("/Library/") || dep.path.hasPrefix("/var/jb/") || dep.path.hasPrefix("/usr/") {
                            _ = LCMachOSetDylibIDAtPath(path, entry.installID)
                        }
                        continue
                    }

                    if LCModuleMachOInspector.isSubstrateAlias(dep.path) {
                        if dep.path != LCModuleMachOInspector.canonicalSubstrateLoadPath,
                           let err = LCMachOChangeDylibPathAtPath(path, dep.path, LCModuleMachOInspector.canonicalSubstrateLoadPath) {
                            warnings.append("Substrate remap failed on \(entry.execURL.lastPathComponent): \(err)")
                        }
                        continue
                    }

                    if let relativeTarget = matchedSiblingTarget(depPath: dep.path, table: siblingRelativePathsByComponent) {
                        let siblingNewPath = "\(siblingPrefix)\(relativeTarget)"
                        if siblingNewPath != dep.path {
                            _ = LCMachOChangeDylibPathAtPath(path, dep.path, siblingNewPath)
                        }
                    }
                }
            }
        }

        return warnings
    }

    private nonisolated static func matchedSiblingTarget(depPath: String, table: [String: String]) -> String? {
        let components = depPath.split(separator: "/").map(String.init)
        for (key, target) in table {
            if components.contains(key) {
                return target
            }
        }
        return nil
    }
}
