//
//  LCModuleDependencyResolver.swift
//  LiveContainerSwiftUI
//

import Foundation

struct LCUnpackedModulePayloads: Sendable {
    let dylibs: [URL]
    let frameworks: [URL]
    let resourceBundles: [URL]
}

/// Discovers LiveContainer modules, unpacks `.deb`/`.zip`/`.framework`/`.dylib` modules safely off-main,
/// detects Substrate/ElleKit/Substitute dependencies, and computes coherent `@rpath` remap tables.
enum LCModuleDependencyResolver {
    nonisolated static let canonicalSubstrateLoadPath = LCModuleMachOInspector.canonicalSubstrateLoadPath

    nonisolated static func isSubstrateAlias(_ path: String) -> Bool {
        LCModuleMachOInspector.isSubstrateAlias(path)
    }

    nonisolated static func discoverLiveContainerModules(appModuleFolder: String?) -> [LCLiveContainerModuleSection] {
        let fm = FileManager.default
        var sections: [LCLiveContainerModuleSection] = []
        var visitedDirs = Set<String>()

        func scanTree(rootURL: URL, baseTitle: String, isAppTree: Bool) {
            let stdRoot = rootURL.standardizedFileURL.path
            guard fm.fileExists(atPath: stdRoot) else { return }

            var queue: [(url: URL, relativeSubpath: String)] = [(rootURL, "")]
            var queueIdx = 0

            while queueIdx < queue.count {
                let entry = queue[queueIdx]
                queueIdx += 1

                let folderURL = entry.url
                let stdPath = folderURL.standardizedFileURL.path
                guard visitedDirs.insert(stdPath).inserted else { continue }

                let items = (try? fm.contentsOfDirectory(
                    at: folderURL,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )) ?? []

                var modules: [URL] = []
                var subfolders: [(url: URL, relativeSubpath: String)] = []

                for item in items {
                    let name = item.lastPathComponent
                    if name == "ModuleLoader.dylib" || name == "TweakLoader.dylib" || name == "ModuleInfo.plist" || name == "TweakInfo.plist" || name == "__MACOSX" {
                        continue
                    }

                    let normalizedName = LCModuleFormatDetector.strippedDisabledSuffix(name)
                    let ext = URL(fileURLWithPath: normalizedName).pathExtension.lowercased()
                    let isSupportedModule = (ext == "dylib" || ext == "framework" || ext == "deb" || ext == "zip")

                    if isSupportedModule {
                        modules.append(item)
                        continue
                    }

                    let rv = try? item.resourceValues(forKeys: [.isDirectoryKey])
                    if rv?.isDirectory == true {
                        // Do not descend into bundle directories (.bundle, .app, .appex, etc.)
                        let lowerExt = ext
                        if lowerExt == "bundle" || lowerExt == "app" || lowerExt == "appex" || lowerExt == "lproj" {
                            continue
                        }
                        let subRel = entry.relativeSubpath.isEmpty ? name : "\(entry.relativeSubpath)/\(name)"
                        subfolders.append((item, subRel))
                    }
                }

                if !modules.isEmpty {
                    let sortedModules = modules.sorted {
                        $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                    }
                    let title = entry.relativeSubpath.isEmpty
                        ? baseTitle
                        : "\(baseTitle) / \(entry.relativeSubpath)"
                    let matchesAppFolder = isAppTree || (appModuleFolder != nil && !appModuleFolder!.isEmpty && entry.relativeSubpath.localizedCaseInsensitiveCompare(appModuleFolder!) == .orderedSame)
                    sections.append(LCLiveContainerModuleSection(
                        folderPath: stdPath,
                        title: title,
                        isAppFolder: matchesAppFolder,
                        urls: sortedModules
                    ))
                }

                for sub in subfolders.sorted(by: { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }) {
                    queue.append(sub)
                }
            }
        }

        if let appModuleFolder, !appModuleFolder.isEmpty {
            scanTree(rootURL: LCPath.modulePath.appendingPathComponent(appModuleFolder, isDirectory: true), baseTitle: "App Modules (\(appModuleFolder))", isAppTree: true)
            scanTree(rootURL: LCPath.lcGroupModulePath.appendingPathComponent(appModuleFolder, isDirectory: true), baseTitle: "Shared App Modules (\(appModuleFolder))", isAppTree: true)
        }

        scanTree(rootURL: LCPath.modulePath, baseTitle: "Global Modules", isAppTree: false)
        scanTree(rootURL: LCPath.lcGroupModulePath, baseTitle: "Shared Global Modules", isAppTree: false)
        return sections
    }

    static func inspectModuleFile(at sourceURL: URL, sourceLabel: String) async throws -> LCPackageQueuedModule {
        try await lcRunOffMain {
            let needsScope = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if needsScope {
                    sourceURL.stopAccessingSecurityScopedResource()
                }
            }

            let fm = FileManager.default
            let displayName = LCModuleFormatDetector.strippedDisabledSuffix(sourceURL.lastPathComponent)
            let ext = URL(fileURLWithPath: displayName).pathExtension.lowercased()
            let detectedFormat = LCModuleFormatDetector.detectFormat(at: sourceURL, fileManager: fm)
            let kind: LCModulePackageKind
            switch detectedFormat {
            case .dylib: kind = .dylib
            case .framework: kind = .framework
            case .deb: kind = .deb
            case .zip, .ipa, .tar: kind = .zip
            case .zstdUnsupported:
                throw "'\(displayName)' uses Zstandard (.zst) compression, which is not supported on iOS."
            case .htmlErrorPage:
                throw "'\(displayName)' is an HTML page, not a valid module binary or archive."
            case .unknown:
                switch ext {
                case "dylib": kind = .dylib
                case "framework": kind = .framework
                case "deb": kind = .deb
                case "zip", "ipa", "tipa", "tar", "gz", "tgz", "xz", "txz", "bz2", "tbz2", "lzma": kind = .zip
                default:
                    throw "Unsupported module format: \(displayName)"
                }
            }

            let probeDir = fm.temporaryDirectory.appendingPathComponent("LCModuleProbe-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: probeDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: probeDir) }

            let payloads = try unpackModuleSynchronously(from: sourceURL, kind: kind, into: probeDir, fileManager: fm)
            let machOURLs: [URL] = payloads.dylibs + payloads.frameworks.compactMap { LCBoundedFileReader.resolveMachOExecutableURL(for: $0) }
            guard !machOURLs.isEmpty else {
                throw "No .dylib or .framework executable found inside \(displayName)."
            }

            // Build set of sibling payload identifiers present in the same module package.
            var bundledSiblingKeys = Set<String>()
            for dylibURL in payloads.dylibs {
                bundledSiblingKeys.insert(dylibURL.lastPathComponent)
            }
            for fwURL in payloads.frameworks {
                bundledSiblingKeys.insert(fwURL.lastPathComponent)
            }

            var needsElleKit = false
            var allHaveArm64 = true
            var unresolved = Set<String>()

            for binURL in machOURLs {
                let report = LCModuleMachOInspector.inspectBinary(at: binURL, siblingKeys: bundledSiblingKeys)
                if !report.isMachOValid || !report.hasArm64iOSSlice {
                    allHaveArm64 = false
                }
                if report.needsSubstrate {
                    needsElleKit = true
                }
                unresolved.formUnion(report.unresolvedDependencies)
            }

            return LCPackageQueuedModule(
                id: UUID(),
                sourceURL: sourceURL,
                displayName: displayName,
                sourceLabel: sourceLabel,
                kind: kind,
                needsElleKit: needsElleKit,
                hasValidArm64Slice: allHaveArm64,
                unresolvedDependencies: unresolved.sorted(),
                payloadCount: payloads.dylibs.count + payloads.frameworks.count,
                fileSize: itemSize(at: sourceURL, fileManager: fm),
                weakLink: false,
                injectIntoExtensions: false
            )
        }
    }

    /// Extracts `.deb` / `.zip` / `.tar.*` / `.ipa` or copies `.dylib` / `.framework` payloads into `workDir`.
    /// Delegates to `LCModuleArchiveUnpacker` so nested archives, `__MACOSX`, `.deb` symlinks, and `.zst` errors are handled uniformly.
    nonisolated static func unpackModuleSynchronously(
        from sourceURL: URL,
        kind: LCModulePackageKind,
        into workDir: URL,
        fileManager fm: FileManager = .default
    ) throws -> LCUnpackedModulePayloads {
        let extracted = try LCModuleArchiveUnpacker.unpackSimplePayloads(from: sourceURL, into: workDir, fileManager: fm)
        return LCUnpackedModulePayloads(
            dylibs: extracted.dylibs,
            frameworks: extracted.frameworks,
            resourceBundles: extracted.resourceBundles
        )
    }

    private nonisolated static func itemSize(at url: URL, fileManager: FileManager) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        if values?.isDirectory != true {
            return Int64(values?.fileSize ?? 0)
        }
        guard let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let fv = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if fv?.isRegularFile == true {
                total += Int64(fv?.fileSize ?? 0)
            }
        }
        return total
    }
}
