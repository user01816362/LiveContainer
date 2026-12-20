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

enum LCStoreDecryptService {
    private static let maxLicenseBytes = 1 * 1024 * 1024
    private static let maxPageKeyBytes = 32 * 1024 * 1024
    private static let maxMetadataBytes = 16 * 1024 * 1024
    private static let accountMetadataKeys: Set<String> = [
        "apple-id", "appleid", "username", "playlistname", "firstname", "lastname",
        "purchaserid", "downloaderid", "dspersonid", "altdsid", "familyid", "accountinfo",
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
        onStage: @Sendable (Double, String) -> Void = { _, _ in }
    ) throws -> LCStoreDecryptResult {
        let valid = credentials.filter { $0.count == 16 }
        guard !valid.isEmpty else { throw LCFairPlayError.noCredential }
        guard source.standardizedFileURL != destination.standardizedFileURL else {
            throw LCFairPlayError.outputExists
        }
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else { throw LCFairPlayError.outputExists }
        guard fm.fileExists(atPath: source.path) else { throw LCFairPlayError.badSize }

        let work = fm.temporaryDirectory.appendingPathComponent(
            "LCFairPlay-\(UUID().uuidString)", isDirectory: true
        )
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let extracted = work.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extracted, withIntermediateDirectories: true)
        let result = work.appendingPathComponent("result.ipa")

        onStage(0.05, "Extracting \(source.lastPathComponent)…")
        let extractError = LCExtractArchiveAtPath(
            source.path,
            extracted.path,
            [.skipUnsafeLinks, .stripLeadingSlashes, .normalizePermissions],
            nil
        )
        if let extractError { throw LCFairPlayError.extractionFailed(extractError) }
        try Task.checkCancellation()

        let relativePaths = (try fm.subpathsOfDirectory(atPath: extracted.path))
            .filter { !$0.contains("\\") && !$0.split(separator: "/").contains("..") }
        guard relativePaths.contains(where: { $0.hasPrefix("Payload/") && $0.contains(".app/") }) else {
            throw LCFairPlayError.missingExecutable
        }
        let info = bundleInfo(in: extracted, relativePaths: relativePaths)

        let plans = try licensePlans(relativePaths: relativePaths, extracted: extracted)
        guard !plans.isEmpty else { throw LCFairPlayError.missingLicense }

        onStage(0.25, "Decrypting \(plans.count) executable\(plans.count == 1 ? "" : "s")…")
        var changed = 0
        for plan in plans {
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
                work: workKey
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
            onStage(0.7, "Removing account data…")
            try redactAccountData(in: extracted, relativePaths: relativePaths)
        }

        onStage(0.85, "Rebuilding IPA…")
        let zipError = LCCreateZipArchive(result.path, [
            ["sourcePath": extracted.path, "archivePrefix": ""]
        ])
        if let zipError { throw LCFairPlayError.archiveFailed(zipError) }
        try Task.checkCancellation()

        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try fm.moveItem(at: result, to: destination)
        onStage(1, "Done")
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
        for path in relativePaths where path.split(separator: "/").contains(where: {
            String($0).caseInsensitiveCompare("SC_Info") == .orderedSame
        }) {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(path))
        }
        for path in relativePaths where path.caseInsensitiveCompare("iTunesMetadata.plist") == .orderedSame {
            let url = root.appendingPathComponent(path)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? NSNumber,
                  size.intValue <= maxMetadataBytes,
                  let data = try? Data(contentsOf: url),
                  var metadata = try? PropertyListSerialization.propertyList(
                      from: data, options: [], format: nil
                  ) as? [String: Any] else { continue }
            for key in Array(metadata.keys) where accountMetadataKeys.contains(key.lowercased()) {
                metadata.removeValue(forKey: key)
            }
            for key in Array(metadata.keys) {
                guard key.caseInsensitiveCompare("com.apple.iTunesStore.downloadInfo") == .orderedSame,
                      var download = metadata[key] as? [String: Any] else { continue }
                for field in Array(download.keys)
                where field.caseInsensitiveCompare("accountInfo") == .orderedSame {
                    download.removeValue(forKey: field)
                }
                metadata[key] = download
            }
            let format: PropertyListSerialization.PropertyListFormat =
                data.starts(with: Data("bplist00".utf8)) ? .binary : .xml
            if let clear = try? PropertyListSerialization.data(
                fromPropertyList: metadata, format: format, options: 0
            ) {
                try clear.write(to: url)
            }
        }
    }
}
