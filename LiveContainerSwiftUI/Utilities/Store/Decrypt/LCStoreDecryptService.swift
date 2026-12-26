//  LCStoreDecryptService.swift
//  LiveContainerSwiftUI
//
//  Safe archive staging and post-processing around iOS system FairPlay.
//  Staging uses probed shared App Group containers; each candidate group is
//  retried on a system FairPlay denial before giving up.

import Foundation

struct LCStoreDecryptOptions: Sendable {
    var redactAccountData: Bool = true
}

struct LCStoreDecryptResult: Sendable {
    let outputURL: URL
    let decryptedSliceCount: Int
    let redacted: Bool
    let bundleIdentifier: String?
    let displayName: String?
    let version: String?
}

enum LCStoreDecryptStage: Sendable {
    case extracting
    case decrypting
    case redacting
    case rebuilding
    case complete

    var localizationKey: String {
        switch self {
        case .extracting: "lc.store.decrypt.stage.extracting"
        case .decrypting: "lc.store.decrypt.stage.decrypting"
        case .redacting: "lc.store.decrypt.stage.redacting"
        case .rebuilding: "lc.store.decrypt.stage.rebuilding"
        case .complete: "lc.store.decrypt.stage.complete"
        }
    }
}

private final class LCStoreArchiveProgress: @unchecked Sendable {
    let value: Progress

    init(totalUnitCount: Int64 = 0) {
        value = Progress(totalUnitCount: totalUnitCount)
    }

    func cancel() { value.cancel() }
}

private final class LCStoreDecryptGate: @unchecked Sendable {
    private let lock = NSLock()
    private var occupied = false

    func acquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !occupied else { return false }
        occupied = true
        return true
    }

    func release() {
        lock.lock()
        occupied = false
        lock.unlock()
    }
}

enum LCStoreDecryptService {
    private static let gate = LCStoreDecryptGate()
    private static let maxArchiveInputBytes: UInt64 = 16 * 1024 * 1024 * 1024
    private static let maxArchiveExpandedBytes: UInt64 = 12 * 1024 * 1024 * 1024
    private static let maxArchiveEntries: UInt64 = 200_000
    private static let maxMetadataBytes = 16 * 1024 * 1024
    private static let accountMetadataKeys: Set<String> = [
        "appleid", "username", "playlistname", "firstname", "lastname", "fullname",
        "purchaserid", "downloaderid", "dspersonid", "altdsid", "familyid", "accountinfo",
        "accountid", "appleaccountid", "ownerid", "buyingaccountid", "purchaseaccountid", "dsid",
    ]

    static func outputURL(for source: URL, in directory: URL) -> URL {
        let stem = source.deletingPathExtension().lastPathComponent + "-decrypted"
        var candidate = directory.appendingPathComponent(stem + ".ipa")
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(stem)-\(suffix).ipa")
            suffix += 1
        }
        return candidate
    }

    static func decrypt(
        source: URL,
        destination: URL,
        options: LCStoreDecryptOptions = LCStoreDecryptOptions(),
        onStage: @escaping @Sendable (Double, LCStoreDecryptStage) -> Void = { _, _ in }
    ) async throws -> LCStoreDecryptResult {
        guard gate.acquire() else { throw LCFairPlayError.operationInProgress }
        defer { gate.release() }

        guard source.standardizedFileURL != destination.standardizedFileURL else {
            throw LCFairPlayError.outputExists
        }
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else { throw LCFairPlayError.outputExists }
        let inputValues = try? source.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey
        ])
        guard inputValues?.isRegularFile == true,
              inputValues?.isSymbolicLink != true,
              let inputSize = inputValues?.fileSize,
              inputSize > 0,
              UInt64(inputSize) <= maxArchiveInputBytes else {
            throw LCFairPlayError.badSize
        }

        let groups = LCSystemFairPlayEnvironment.writableGroups()
        guard !groups.isEmpty else { throw LCFairPlayError.noWritableGroup }
        var tried = Set<String>()
        var lastFailure = LCFairPlayError.noWritableGroup
        var lastDetail = ""

        for _ in 0..<groups.count {
            do {
                let staging = try LCSystemFairPlayEnvironment.makeStagingDirectory(excluding: tried)
                tried.insert(staging.group)
                return try await run(
                    staging: staging,
                    source: source,
                    destination: destination,
                    options: options,
                    onStage: onStage
                )
            } catch let diagnostic as LCStoreDecryptDiagnosticError {
                lastFailure = diagnostic.underlying
                lastDetail = diagnostic.detail
                switch diagnostic.underlying {
                case .systemFairPlayRejected, .systemFairPlayNoContext:
                    continue
                default:
                    throw diagnostic
                }
            } catch let error as LCFairPlayError {
                lastFailure = error
                if case .appGroupUnavailable = error { continue }
                throw error
            }
        }
        throw LCStoreDecryptDiagnosticError(underlying: lastFailure, detail: lastDetail)
    }

    private static func run(
        staging: LCSystemFairPlayStaging,
        source: URL,
        destination: URL,
        options: LCStoreDecryptOptions,
        onStage: @escaping @Sendable (Double, LCStoreDecryptStage) -> Void
    ) async throws -> LCStoreDecryptResult {
        let work = staging.url
        let fm = FileManager.default
        defer { try? fm.removeItem(at: work) }
        let extracted = work.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extracted, withIntermediateDirectories: true)
        let result = work.appendingPathComponent("result.ipa")
        let collector = LCSystemFairPlayDiagnosticCollector()
        collector.append("entry=\(staging.resolvedSymbol) group=\(staging.group) source=\(staging.source)")
        collector.append("environment:\n\(LCSystemFairPlayEnvironment.describe())")

        do {
            onStage(0.05, .extracting)
            let extractionProgress = LCStoreArchiveProgress()
            let extractionMonitor = Task.detached {
                while !Task.isCancelled {
                    let rawFraction = extractionProgress.value.fractionCompleted
                    let fraction = rawFraction.isFinite ? min(1, max(0, rawFraction)) : 0
                    onStage(0.05 + fraction * 0.2, .extracting)
                    try? await Task.sleep(for: .milliseconds(120))
                }
            }
            let extractError = await withTaskCancellationHandler {
                LCExtractArchiveAtPathWithLimits(
                    source.path,
                    extracted.path,
                    [.skipUnsafeLinks, .stripLeadingSlashes, .normalizePermissions, .rejectDuplicatePaths],
                    maxArchiveExpandedBytes,
                    maxArchiveEntries,
                    extractionProgress.value
                )
            } onCancel: {
                extractionProgress.cancel()
            }
            extractionMonitor.cancel()
            await extractionMonitor.value
            try Task.checkCancellation()
            if let extractError {
                if extractError == "Archive contains duplicate entry paths." {
                    throw LCFairPlayError.duplicatePath
                }
                throw LCFairPlayError.extractionFailed(extractError)
            }

            let relativePaths = try safeRelativePaths(in: extracted)
            guard relativePaths.contains(where: { $0.hasPrefix("Payload/") && $0.contains(".app/") }) else {
                throw LCFairPlayError.missingExecutable
            }
            let info = bundleInfo(in: extracted, relativePaths: relativePaths)

            let binaries = try encryptedBinaries(relativePaths: relativePaths, extracted: extracted)
            guard !binaries.isEmpty else { throw LCFairPlayError.noEncryptedSlice }
            try replicateSinf(for: binaries, relativePaths: relativePaths, extracted: extracted)

            onStage(0.25, .decrypting)
            var changed = 0
            let totalSlices = binaries.reduce(0) { $0 + $1.slices.count }
            let cancellation = LCSystemFairPlayCancellation()
            var sliceIndex = 0
            for binary in binaries {
                try Task.checkCancellation()
                for slice in binary.slices {
                    try Task.checkCancellation()
                    let completedSlices = changed
                    sliceIndex += 1
                    let scratch = work.appendingPathComponent("slice-\(sliceIndex).fpdec")
                    defer { try? fm.removeItem(at: scratch) }
                    collector.append("binary=\(binary.relativePath) slice=\(slice.base) size=\(slice.size)")
                    try await LCSystemFairPlayRangeDecryptor.decrypt(
                        sourceURL: binary.url,
                        scratchURL: scratch,
                        slice: slice,
                        cancellation: cancellation,
                        collector: collector
                    ) { fraction in
                        let aggregate = (Double(completedSlices) + fraction) / Double(max(1, totalSlices))
                        onStage(0.25 + aggregate * 0.4, .decrypting)
                    }
                    _ = try fm.replaceItemAt(binary.url, withItemAt: scratch)
                    changed += 1
                }
            }
            guard changed > 0 else { throw LCFairPlayError.noEncryptedSlice }

            for path in relativePaths where path.hasPrefix("Payload/") {
                guard let url = safeStagedURL(path, in: extracted),
                      isRegularFile(at: url, relativeTo: extracted) else { continue }
                if try LCFairPlayMachO.containsEncryptedSlices(at: url) {
                    throw LCFairPlayError.incompleteDecryption
                }
            }

            if options.redactAccountData {
                onStage(0.7, .redacting)
                do {
                    try redactAccountData(in: extracted, relativePaths: relativePaths)
                } catch {
                    throw LCFairPlayError.redactionFailed
                }
            }

            onStage(0.85, .rebuilding)
            // Redaction removes SC_Info trees, so re-enumerate before sizing.
            let archivePaths = try safeRelativePaths(in: extracted)
            let zipProgress = LCStoreArchiveProgress(
                totalUnitCount: try archiveByteCount(in: extracted, paths: archivePaths)
            )
            let zipMonitor = Task.detached {
                while !Task.isCancelled {
                    let rawFraction = zipProgress.value.fractionCompleted
                    let fraction = rawFraction.isFinite ? min(1, max(0, rawFraction)) : 0
                    onStage(0.85 + fraction * 0.14, .rebuilding)
                    try? await Task.sleep(for: .milliseconds(120))
                }
            }
            let zipError = await withTaskCancellationHandler {
                LCCreateZipArchiveWithProgress(result.path, [
                    ["sourcePath": extracted.path, "archivePrefix": ""]
                ], zipProgress.value)
            } onCancel: {
                zipProgress.cancel()
            }
            zipMonitor.cancel()
            await zipMonitor.value
            try Task.checkCancellation()
            if let zipError { throw LCFairPlayError.archiveFailed(zipError) }

            let parent = destination.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            try fm.moveItem(at: result, to: destination)
            do {
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                var output = destination
                try output.setResourceValues(values)
            } catch {
                try? fm.removeItem(at: destination)
                throw error
            }
            onStage(1, .complete)
            return LCStoreDecryptResult(
                outputURL: destination,
                decryptedSliceCount: changed,
                redacted: options.redactAccountData,
                bundleIdentifier: info?.bundleIdentifier,
                displayName: info?.displayName,
                version: info?.version
            )
        } catch {
            if let failure = error as? LCFairPlayError {
                throw LCStoreDecryptDiagnosticError(underlying: failure, detail: collector.text())
            }
            throw error
        }
    }

    // MARK: - System FairPlay inputs

    private struct FairPlayBinaryPlan {
        let relativePath: String
        let url: URL
        let slices: [LCFairPlaySlice]
    }

    private static func encryptedBinaries(
        relativePaths: [String],
        extracted: URL
    ) throws -> [FairPlayBinaryPlan] {
        var result: [FairPlayBinaryPlan] = []
        for path in relativePaths where path.hasPrefix("Payload/") && path.contains(".app/") {
            guard let url = safeStagedURL(path, in: extracted),
                  isRegularFile(at: url, relativeTo: extracted),
                  try LCFairPlayMachO.isMachO(at: url) else { continue }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let size = (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let slices: [LCFairPlaySlice]
            do {
                slices = try LCFairPlayMachO.slices(in: LCMachOFile(handle: handle, count: size))
            } catch LCFairPlayError.unsupportedMachO {
                continue
            }
            if !slices.isEmpty {
                result.append(FairPlayBinaryPlan(relativePath: path, url: url, slices: slices))
            }
        }
        return result
    }

    private static func replicateSinf(
        for binaries: [FairPlayBinaryPlan],
        relativePaths: [String],
        extracted: URL
    ) throws {
        for binary in binaries {
            guard let license = licensePlan(
                for: binary.relativePath,
                relativePaths: relativePaths,
                extracted: extracted
            ) else {
                throw LCFairPlayError.missingLicense
            }
            for relative in license.replicationPaths {
                try copySinf(license.source, to: relative, extracted: extracted)
            }
            let parent = (binary.relativePath as NSString).deletingLastPathComponent
            let filename = URL(fileURLWithPath: binary.relativePath).lastPathComponent
            try copySinf(license.source, to: parent + "/SC_Info/" + filename + ".sinf", extracted: extracted)
        }
    }

    private static func licensePlan(
        for binaryPath: String,
        relativePaths: [String],
        extracted: URL
    ) -> SinfPlan? {
        for bundle in enclosingAppPaths(for: binaryPath) {
            if let license = primarySinf(in: bundle, relativePaths: relativePaths, extracted: extracted) {
                return license
            }
        }
        return nil
    }

    private struct SinfPlan {
        let source: URL
        let replicationPaths: [String]
    }

    private static func primarySinf(
        in bundle: String,
        relativePaths: [String],
        extracted: URL
    ) -> SinfPlan? {
        let paths = Set(relativePaths)
        let scInfo = bundle + "/SC_Info"
        let manifestPath = scInfo + "/Manifest.plist"
        if paths.contains(manifestPath),
           let manifestURL = safeStagedURL(manifestPath, in: extracted),
           isRegularFile(at: manifestURL, relativeTo: extracted),
           let data = try? Data(contentsOf: manifestURL),
           data.count <= maxMetadataBytes,
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let sourcePaths = plist["SinfPaths"] as? [String] {
            let resolved = sourcePaths.compactMap { resolveBundlePath($0, bundle: bundle) }
                .filter { $0.lowercased().hasSuffix(".sinf") && paths.contains($0) }
            // Prefer the SINF matching CFBundleExecutable, then the first valid entry.
            let infoPath = bundle + "/Info.plist"
            let preferredName = (try? Data(contentsOf: extracted.appendingPathComponent(infoPath)))
                .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
                .flatMap { $0["CFBundleExecutable"] as? String }
                .map { $0 + ".sinf" }
            let chosen = resolved.first { preferredName != nil && $0.hasSuffix("/" + preferredName!) }
                ?? resolved.first
            if let chosen, let url = safeStagedURL(chosen, in: extracted),
               isRegularFile(at: url, relativeTo: extracted) {
                let replicationPaths = (plist["SinfReplicationPaths"] as? [String] ?? []).compactMap {
                    resolveBundlePath($0, bundle: bundle)
                }.filter { $0.lowercased().hasSuffix(".sinf") }
                return SinfPlan(source: url, replicationPaths: replicationPaths)
            }
        }

        let infoPath = bundle + "/Info.plist"
        var executable: String?
        if paths.contains(infoPath),
           let infoURL = safeStagedURL(infoPath, in: extracted),
           isRegularFile(at: infoURL, relativeTo: extracted),
           let data = try? Data(contentsOf: infoURL),
           let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            executable = info["CFBundleExecutable"] as? String
        }
        guard let executable, isSafeRelativePath(executable), !executable.contains("/") else { return nil }
        let fallback = scInfo + "/" + executable + ".sinf"
        guard paths.contains(fallback), let url = safeStagedURL(fallback, in: extracted),
              isRegularFile(at: url, relativeTo: extracted) else { return nil }
        return SinfPlan(source: url, replicationPaths: [])
    }

    private static func resolveBundlePath(_ rawPath: String, bundle: String) -> String? {
        guard isSafeRelativePath(rawPath) else { return nil }
        if rawPath == bundle || rawPath.hasPrefix(bundle + "/") { return rawPath }
        if rawPath.hasPrefix("SC_Info/") { return bundle + "/" + rawPath }
        return bundle + "/SC_Info/" + rawPath
    }

    private static func copySinf(_ source: URL, to relativePath: String, extracted: URL) throws {
        guard let destination = safeStagedURL(relativePath, in: extracted) else {
            throw LCFairPlayError.unsafePath
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            guard isRegularFile(at: destination, relativeTo: extracted) else {
                throw LCFairPlayError.unsafePath
            }
            // Replace a stale shipped SINF so fairplayd reads the primary license
            // at the exact <dir>/SC_Info/<binary>.sinf path it resolves by path.
            if try Data(contentsOf: source) != Data(contentsOf: destination) {
                try fm.removeItem(at: destination)
                try fm.copyItem(at: source, to: destination)
            }
            return
        }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard safeStagedURL(relativePath, in: extracted) != nil else { throw LCFairPlayError.unsafePath }
        try fm.copyItem(at: source, to: destination)
    }

    private static func enclosingAppPaths(for path: String) -> [String] {
        let components = path.split(separator: "/").map(String.init)
        return components.indices.reversed()
            .filter { components[$0].hasSuffix(".app") }
            .map { components[...$0].joined(separator: "/") }
    }

    private static func safeStagedURL(_ relativePath: String, in root: URL) -> URL? {
        guard isSafeRelativePath(relativePath), hasNoSymlinkAncestors(relativePath, in: root) else { return nil }
        return root.appendingPathComponent(relativePath)
    }

    private static func isSafeRelativePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\") && !path.contains("\0")
            && path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    private static func hasNoSymlinkAncestors(_ relativePath: String, in root: URL) -> Bool {
        guard isSafeRelativePath(relativePath) else { return false }
        var current = root
        let components = relativePath.split(separator: "/").map(String.init)
        for (index, component) in components.enumerated() {
            current.appendPathComponent(component)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: current.path) else {
                if index == components.count - 1 { return true }
                continue
            }
            let type = attributes[.type] as? FileAttributeType
            guard type != .typeSymbolicLink else { return false }
            if index < components.count - 1, type != .typeDirectory { return false }
        }
        return true
    }

    private static func isRegularFile(at url: URL, relativeTo root: URL) -> Bool {
        let rootPath = root.standardizedFileURL.path
        let filePath = url.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard filePath.hasPrefix(prefix) else { return false }
        let relative = String(filePath.dropFirst(prefix.count))
        guard hasNoSymlinkAncestors(relative, in: root),
              let attributes = try? FileManager.default.attributesOfItem(atPath: filePath) else { return false }
        return (attributes[.type] as? FileAttributeType) == .typeRegular
    }

    private static func archiveByteCount(in root: URL, paths: [String]) throws -> Int64 {
        var total: UInt64 = 0
        for path in paths {
            let components = path.split(separator: "/")
            guard !components.contains(where: {
                $0 == ".DS_Store" || $0 == "__MACOSX" || $0.hasPrefix("._")
            }) else { continue }
            let url = root.appendingPathComponent(path)
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  let fileSize = values.fileSize,
                  fileSize >= 0 else { continue }
            let (next, overflow) = total.addingReportingOverflow(UInt64(fileSize))
            guard !overflow, next <= maxArchiveExpandedBytes else { throw LCFairPlayError.badSize }
            total = next
        }
        return Int64(max(1, total))
    }

    private static func safeRelativePaths(in directory: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: directory.path)
            .filter(isSafeRelativePath)
    }

    // MARK: - Metadata

    private struct BundleInfo {
        let bundleIdentifier: String?
        let displayName: String?
        let version: String?
    }

    private static func bundleInfo(in root: URL, relativePaths: [String]) -> BundleInfo? {
        let candidates = relativePaths.filter {
            $0.hasPrefix("Payload/") && $0.contains(".app/") && $0.hasSuffix("/Info.plist")
        }
        for path in candidates.sorted() {
            guard let url = safeStagedURL(path, in: root), isRegularFile(at: url, relativeTo: root) else { continue }
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? NSNumber,
                  size.intValue <= maxMetadataBytes,
                  let data = try? Data(contentsOf: url) else { continue }
            guard let plist = try? PropertyListSerialization.propertyList(
                from: data,
                options: [], format: nil
            ) as? [String: Any] else { continue }
            return BundleInfo(
                bundleIdentifier: plist["CFBundleIdentifier"] as? String,
                displayName: plist["CFBundleDisplayName"] as? String
                    ?? plist["CFBundleName"] as? String,
                version: plist["CFBundleShortVersionString"] as? String
            )
        }
        return nil
    }

    private static func redactAccountData(in root: URL, relativePaths: [String]) throws {
        var scInfoDirectories = Set<String>()
        for path in relativePaths {
            let components = path.split(separator: "/").map(String.init)
            if let index = components.firstIndex(where: { $0.caseInsensitiveCompare("SC_Info") == .orderedSame }) {
                scInfoDirectories.insert(components.prefix(index + 1).joined(separator: "/"))
            }
        }
        for path in scInfoDirectories {
            guard hasNoSymlinkAncestors(path, in: root) else { throw LCFairPlayError.unsafePath }
            let url = root.appendingPathComponent(path)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
        for path in relativePaths where URL(fileURLWithPath: path).lastPathComponent
            .caseInsensitiveCompare("iTunesMetadata.plist") == .orderedSame {
            guard let url = safeStagedURL(path, in: root), isRegularFile(at: url, relativeTo: root) else {
                throw LCFairPlayError.unsafePath
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard (attributes[.type] as? FileAttributeType) == .typeRegular,
                  let size = attributes[.size] as? NSNumber,
                  size.intValue <= maxMetadataBytes else { throw LCFairPlayError.redactionFailed }
            let data = try Data(contentsOf: url)
            guard let metadata = try PropertyListSerialization.propertyList(
                from: data, options: [], format: nil
            ) as? [String: Any],
                  let redacted = redactPropertyList(metadata) as? [String: Any] else {
                throw LCFairPlayError.redactionFailed
            }
            let format: PropertyListSerialization.PropertyListFormat =
                data.starts(with: Data("bplist00".utf8)) ? .binary : .xml
            let clear = try PropertyListSerialization.data(
                fromPropertyList: redacted, format: format, options: 0
            )
            try clear.write(to: url, options: .atomic)
        }
    }

    private static func redactPropertyList(_ value: Any) -> Any {
        if let dictionary = value as? [String: Any] {
            var result: [String: Any] = [:]
            for (key, value) in dictionary {
                let normalized = key.lowercased().filter { $0.isLetter || $0.isNumber }
                guard !accountMetadataKeys.contains(normalized) else { continue }
                result[key] = redactPropertyList(value)
            }
            return result
        }
        if let array = value as? [Any] {
            return array.map(redactPropertyList)
        }
        return value
    }
}
