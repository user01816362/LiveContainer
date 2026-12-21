//  LCStoreDecryptService.swift
//  LiveContainerSwiftUI
//
//  SPDX-License-Identifier: GPL-3.0-only
//  Derived from the Re13orn/IPA-Decrypt Swift port of fairplay-decrypt.
//
//  File-based FairPlay decryption. It never contacts Apple, never mints a
//  credential, and needs no jailbreak, companion Mac or private entitlement.
//  The 16-byte credential is supplied by the user and stored separately by
//  LCStoreCredentialStore.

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

enum LCStoreDecryptService {
    private static let maxArchiveInputBytes: UInt64 = 16 * 1024 * 1024 * 1024
    private static let maxArchiveExpandedBytes: UInt64 = 12 * 1024 * 1024 * 1024
    private static let maxArchiveEntries: UInt64 = 200_000
    private static let maxLicenseBytes = 1 * 1024 * 1024
    private static let maxPageKeyBytes = 32 * 1024 * 1024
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
        credentials: [Data],
        options: LCStoreDecryptOptions = LCStoreDecryptOptions(),
        onStage: @escaping @Sendable (Double, LCStoreDecryptStage) -> Void = { _, _ in }
    ) async throws -> LCStoreDecryptResult {
        let valid = credentials.filter { $0.count == 16 }
        guard !valid.isEmpty else { throw LCFairPlayError.noCredential }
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

        let work = fm.temporaryDirectory.appendingPathComponent(
            "LCFairPlay-\(UUID().uuidString)", isDirectory: true
        )
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: work.path)
        defer { try? fm.removeItem(at: work) }
        let extracted = work.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extracted, withIntermediateDirectories: true)
        try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: extracted.path)
        let result = work.appendingPathComponent("result.ipa")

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
        try protectTree(at: extracted)
        try Task.checkCancellation()

        let relativePaths = try safeRelativePaths(in: extracted)
        guard relativePaths.contains(where: { $0.hasPrefix("Payload/") && $0.contains(".app/") }) else {
            throw LCFairPlayError.missingExecutable
        }
        let info = bundleInfo(in: extracted, relativePaths: relativePaths)

        let plans = try licensePlans(relativePaths: relativePaths, extracted: extracted)
        guard !plans.isEmpty else { throw LCFairPlayError.missingLicense }

        onStage(0.25, .decrypting)
        var changed = 0
        for (planIndex, plan) in plans.enumerated() {
            try Task.checkCancellation()
            let sinf = try limitedData(at: plan.sinf, max: maxLicenseBytes)
            let supf = try limitedData(at: plan.supf, max: maxPageKeyBytes)
            guard let workKey = valid.lazy.compactMap({ try? LCFairPlayCrypto.unwrap(sinf, key: $0) }).first else {
                throw LCFairPlayError.credentialMismatch
            }
            let handle = try FileHandle(forUpdating: plan.executable)
            defer { try? handle.close() }
            let attributes = try fm.attributesOfItem(atPath: plan.executable.path)
            let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            let slices = try LCFairPlayMachO.slices(in: LCMachOFile(handle: handle, count: size))
            guard !slices.isEmpty else { continue }
            try LCFairPlayMachO.decrypt(
                LCMachOFile(handle: handle, count: size),
                slices: slices,
                supf: supf,
                work: workKey,
                onProgress: { fraction in
                    let aggregate = (Double(planIndex) + fraction) / Double(plans.count)
                    onStage(0.25 + aggregate * 0.4, .decrypting)
                }
            )
            changed += slices.count
        }
        guard changed > 0 else { throw LCFairPlayError.noEncryptedSlice }

        for path in relativePaths where path.hasPrefix("Payload/") {
            let url = extracted.appendingPathComponent(path)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
                  values.isRegularFile == true else { continue }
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
        // Redaction removes SC_Info trees, so the path snapshot taken before
        // decryption is stale here. Re-enumerate the staged tree before sizing
        // the archive to avoid statting files that no longer exist.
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
        try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: parent.path)
        var parentValues = URLResourceValues()
        parentValues.isExcludedFromBackup = true
        var protectedParent = parent
        try protectedParent.setResourceValues(parentValues)
        try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: result.path)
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
    }

    // MARK: - License plans

    private struct LicensePlan {
        let sinf: URL
        let supf: URL
        let executable: URL
    }

    private static func licensePlans(
        relativePaths: [String],
        extracted: URL
    ) throws -> [LicensePlan] {
        let paths = Set(relativePaths)
        var plans: [String: LicensePlan] = [:]
        let suffixes = [".v5.supf", ".v4.supp", ".supf", ".supp"]
        var selected: [String: (path: String, suffix: String, rank: Int)] = [:]
        for path in relativePaths where path.contains("/SC_Info/") {
            guard let suffix = suffixes.first(where: { path.hasSuffix($0) }),
                  let boundary = path.range(of: "/SC_Info/", options: .backwards) else { continue }
            let bundle = String(path[..<boundary.lowerBound])
            let file = String(path[boundary.upperBound...].dropLast(suffix.count))
            let executable = bundle + "/" + file
            let rank = suffixes.firstIndex(of: suffix)!
            if let current = selected[executable], current.rank <= rank { continue }
            selected[executable] = (path, suffix, rank)
        }

        for (executable, selection) in selected.sorted(by: { $0.key < $1.key }) {
            guard let boundary = selection.path.range(of: "/SC_Info/", options: .backwards) else { continue }
            let bundle = String(selection.path[..<boundary.lowerBound])
            let file = String(selection.path[boundary.upperBound...].dropLast(selection.suffix.count))
            guard paths.contains(executable) else { throw LCFairPlayError.missingExecutable }
            let scInfo = bundle + "/SC_Info/"
            let prefersV4 = selection.suffix == ".v5.supf" || selection.suffix == ".v4.supp"
            let candidates = prefersV4
                ? [scInfo + file + ".v4.sinf", scInfo + file + ".sinf"]
                : [scInfo + file + ".sinf", scInfo + file + ".v4.sinf"]
            guard let sinfPath = candidates.first(where: paths.contains)
                    ?? enclosingAppSinf(relativePaths: relativePaths, bundle: bundle) else {
                throw LCFairPlayError.missingLicense
            }
            plans[executable] = LicensePlan(
                sinf: extracted.appendingPathComponent(sinfPath),
                supf: extracted.appendingPathComponent(selection.path),
                executable: extracted.appendingPathComponent(executable)
            )
        }
        return plans.values.sorted { $0.executable.path < $1.executable.path }
    }

    private static func enclosingAppSinf(relativePaths: [String], bundle: String) -> String? {
        let components = bundle.split(separator: "/").map(String.init)
        for end in components.indices.reversed() where components[end].hasSuffix(".app") {
            let app = components[...end].joined(separator: "/")
            let scInfo = app + "/SC_Info/"
            let candidates = relativePaths.filter {
                $0.hasPrefix(scInfo) && $0.hasSuffix(".sinf")
                    && !$0.dropFirst(scInfo.count).contains("/")
            }.sorted()
            guard !candidates.isEmpty else { continue }
            let appName = String(components[end].dropLast(4))
            for suffix in [".sinf", ".v4.sinf"] {
                let preferred = scInfo + appName + suffix
                if candidates.contains(preferred) { return preferred }
            }
            return candidates.first(where: { !$0.hasSuffix(".v4.sinf") }) ?? candidates.first
        }
        return nil
    }

    private static func limitedData(at url: URL, max: Int) throws -> Data {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber, size.intValue <= max else {
            throw LCFairPlayError.licenseTooLarge
        }
        return try Data(contentsOf: url)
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
            .filter { !$0.contains("\\") && !$0.split(separator: "/").contains("..") }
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
            let url = root.appendingPathComponent(path)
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
            let url = root.appendingPathComponent(path)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
        for path in relativePaths where URL(fileURLWithPath: path).lastPathComponent
            .caseInsensitiveCompare("iTunesMetadata.plist") == .orderedSame {
            let url = root.appendingPathComponent(path)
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
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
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

    private static func protectTree(at root: URL) throws {
        let fm = FileManager.default
        try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: root.path)
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        ) else { return }
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true,
                  values.isRegularFile == true || values.isDirectory == true else { continue }
            try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        }
    }
}
