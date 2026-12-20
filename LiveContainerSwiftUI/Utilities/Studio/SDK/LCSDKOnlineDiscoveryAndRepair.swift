//
//  LCSDKOnlineDiscoveryAndRepair.swift
//  LiveContainerSwiftUI
//
//  Online GitHub SDK repository discovery, installed SDK integrity
//  verification, and arm64 `.tbd` repair helpers for `LCSDKImportPipeline`.
//

import Foundation

extension LCSDKImportPipeline {
    // MARK: - Online GitHub SDK Discovery

    private struct GitHubRelease: Decodable, Sendable {
        struct Asset: Decodable, Sendable {
            let name: String
            let browserDownloadURL: String
            let size: Int64?

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
                case size
            }
        }

        let tagName: String
        let name: String?
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case assets
        }
    }

    private struct GitHubContentItem: Decodable, Sendable {
        let name: String
        let type: String
        let size: Int64?
        let downloadURL: String?

        enum CodingKeys: String, CodingKey {
            case name
            case type
            case size
            case downloadURL = "download_url"
        }
    }

    static func normalizeGitHubRepo(_ raw: String) throws -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://github.com/", "http://github.com/", "github.com/"] {
            if cleaned.lowercased().hasPrefix(prefix) {
                cleaned = String(cleaned.dropFirst(prefix.count))
                break
            }
        }
        if cleaned.hasSuffix(".git") {
            cleaned = String(cleaned.dropLast(4))
        }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        let parts = cleaned.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let validChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        guard parts.count == 2,
              !parts[0].isEmpty, !parts[1].isEmpty,
              parts[0].unicodeScalars.allSatisfy({ validChars.contains($0) }),
              parts[1].unicodeScalars.allSatisfy({ validChars.contains($0) }) else {
            throw LCSDKManagerError.networkError("Invalid GitHub repository '\(raw)'. Expected 'owner/repo' (e.g. 'theos/sdks').")
        }
        return "\(parts[0])/\(parts[1])"
    }

    static func searchOnlineSDKs(
        query: String?,
        repos: [String]
    ) async throws -> [LCSDKRemoteCandidate] {
        var collected: [LCSDKRemoteCandidate] = []
        var repoErrors: [String] = []
        var succeededRepoCount = 0

        for repo in repos {
            try Task.checkCancellation()
            do {
                let repoCandidates = try await fetchCandidatesFromGitHubRepo(repo)
                succeededRepoCount += 1
                collected.append(contentsOf: repoCandidates)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                repoErrors.append("\(repo): \(error.localizedDescription)")
            }
        }

        if succeededRepoCount == 0 && collected.isEmpty && !repoErrors.isEmpty {
            throw LCSDKManagerError.networkError(
                "Failed to query GitHub SDK repositories (\(repoErrors.joined(separator: "; ")))."
            )
        }

        // Deduplicate by downloadURL while preserving discovery order.
        var seenURLs = Set<String>()
        var unique: [LCSDKRemoteCandidate] = []
        unique.reserveCapacity(collected.count)
        for candidate in collected {
            let key = candidate.downloadURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty && seenURLs.insert(key).inserted {
                unique.append(candidate)
            }
        }

        // Optional version/substring filter.
        let filtered: [LCSDKRemoteCandidate]
        if let rawQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines), !rawQuery.isEmpty {
            let lowered = rawQuery.lowercased()
            let strippedVersionQuery: String = {
                if lowered.hasPrefix("ios ") {
                    return String(lowered.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                }
                if lowered.hasPrefix("iphoneos") {
                    return String(lowered.dropFirst(8)).trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
                }
                return lowered
            }()

            filtered = unique.filter { item in
                let verLower = item.version.lowercased()
                if verLower.contains(lowered) || (!strippedVersionQuery.isEmpty && verLower.contains(strippedVersionQuery)) {
                    return true
                }
                if item.filename.lowercased().contains(lowered)
                    || item.sourceRepo.lowercased().contains(lowered)
                    || item.releaseTag.lowercased().contains(lowered)
                    || item.notes.lowercased().contains(lowered) {
                    return true
                }
                return false
            }
        } else {
            filtered = unique
        }

        return filtered.sorted { lhs, rhs in
            let verOrder = compareVersions(lhs.version, rhs.version)
            if verOrder != .orderedSame {
                return verOrder == .orderedDescending
            }
            if lhs.filename != rhs.filename {
                return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending
            }
            return lhs.sourceRepo < rhs.sourceRepo
        }
    }

    private static func fetchCandidatesFromGitHubRepo(_ repo: String) async throws -> [LCSDKRemoteCandidate] {
        var releaseError: Error?
        var releaseCandidates: [LCSDKRemoteCandidate] = []

        if let releasesURL = URL(string: "https://api.github.com/repos/\(repo)/releases?per_page=30") {
            do {
                let data = try await fetchGitHubAPI(url: releasesURL)
                let releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
                for release in releases {
                    let releaseLabel = release.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let noteText = releaseLabel.isEmpty
                        ? "GitHub release \(release.tagName) from \(repo)"
                        : "\(releaseLabel) (\(release.tagName)) from \(repo)"

                    for asset in release.assets {
                        guard let parsed = parseRemoteSDKFilename(asset.name),
                              !asset.browserDownloadURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            continue
                        }
                        releaseCandidates.append(
                            LCSDKRemoteCandidate(
                                version: parsed.version,
                                filename: asset.name,
                                downloadURL: asset.browserDownloadURL,
                                sourceRepo: repo,
                                releaseTag: release.tagName,
                                sizeBytes: asset.size,
                                archiveFormat: parsed.archiveFormat,
                                notes: noteText
                            )
                        )
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                releaseError = error
            }
        }

        if !releaseCandidates.isEmpty {
            return releaseCandidates
        }

        // Fallback to `/contents` for repos like `theos/sdks` that host archives directly in the repository tree.
        guard let contentsURL = URL(string: "https://api.github.com/repos/\(repo)/contents") else {
            if let releaseError { throw releaseError }
            return []
        }

        do {
            let data = try await fetchGitHubAPI(url: contentsURL)
            let items = try JSONDecoder().decode([GitHubContentItem].self, from: data)
            var treeCandidates: [LCSDKRemoteCandidate] = []

            for item in items where item.type.lowercased() == "file" {
                guard let downloadURL = item.downloadURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !downloadURL.isEmpty,
                      let parsed = parseRemoteSDKFilename(item.name) else {
                    continue
                }
                // Skip tiny Git LFS pointer stubs (< 512 bytes).
                if let size = item.size, size < 512 {
                    continue
                }
                treeCandidates.append(
                    LCSDKRemoteCandidate(
                        version: parsed.version,
                        filename: item.name,
                        downloadURL: downloadURL,
                        sourceRepo: repo,
                        releaseTag: "tree",
                        sizeBytes: item.size,
                        archiveFormat: parsed.archiveFormat,
                        notes: "Repository tree archive from \(repo)"
                    )
                )
            }
            return treeCandidates
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let releaseError {
                throw releaseError
            }
            throw error
        }
    }

    private static func fetchGitHubAPI(url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("LiveContainer-Builder", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LCSDKManagerError.networkError("Invalid HTTP response from GitHub API.")
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 403 || http.statusCode == 429 {
                throw LCSDKManagerError.networkError("GitHub API rate limit reached (HTTP \(http.statusCode)). Try again shortly or provide a direct SDK URL.")
            }
            throw LCSDKManagerError.networkError("GitHub API returned HTTP \(http.statusCode) for \(url.path).")
        }
        return data
    }

    private static func parseRemoteSDKFilename(_ filename: String) -> (version: String, archiveFormat: String)? {
        let lower = filename.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lower.contains("iphoneos"),
              !lower.contains("simulator"),
              lower.contains("sdk") else {
            return nil
        }

        let formatMap: [(suffix: String, format: String)] = [
            (".tar.xz", "tar.xz"),
            (".txz", "tar.xz"),
            (".tar.gz", "tar.gz"),
            (".tgz", "tar.gz"),
            (".tar.bz2", "tar.bz2"),
            (".tar.zst", "tar.zst"),
            (".zip", "zip")
        ]

        guard let matchedFormat = formatMap.first(where: { lower.hasSuffix($0.suffix) })?.format else {
            return nil
        }

        guard let regex = try? NSRegularExpression(pattern: #"(?i)iphoneos[._-]?(\d+(?:\.\d+)*)"#) else {
            return nil
        }
        let range = NSRange(filename.startIndex..<filename.endIndex, in: filename)
        guard let match = regex.firstMatch(in: filename, range: range),
              match.numberOfRanges >= 2,
              let verRange = Range(match.range(at: 1), in: filename) else {
            return nil
        }

        let version = String(filename[verRange])
        guard !version.isEmpty else { return nil }
        return (version, matchedFormat)
    }

    // MARK: - SDK Verification & Repair

    static func verifySDK(version: String, rootURL: URL) -> LCSDKVerificationReport {
        let fm = FileManager()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            let issue = "SDK directory not found at \(rootURL.path)."
            return LCSDKVerificationReport(
                version: version,
                rootPath: rootURL.path,
                isValid: false,
                hasSDKSettings: false,
                hasLibSystemTBD: false,
                hasSwiftStdlib: false,
                hasUIKitFramework: false,
                hasSwiftUIFramework: false,
                tbdNormalizedForArm64: false,
                tbdFilesChecked: 0,
                tbdFilesNeedingArm64: 0,
                diskBytes: 0,
                issues: [issue],
                summary: "iOS \(version) SDK is missing."
            )
        }

        var issues: [String] = []

        // 1. SDKSettings.json or SDKSettings.plist
        let jsonURL = rootURL.appendingPathComponent("SDKSettings.json")
        let plistURL = rootURL.appendingPathComponent("SDKSettings.plist")
        let hasSDKSettings: Bool = {
            if fm.fileExists(atPath: jsonURL.path),
               let data = try? Data(contentsOf: jsonURL),
               (try? JSONSerialization.jsonObject(with: data)) is [String: Any] {
                return true
            }
            if fm.fileExists(atPath: plistURL.path),
               let data = try? Data(contentsOf: plistURL),
               (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) is [String: Any] {
                return true
            }
            return false
        }()
        if !hasSDKSettings {
            issues.append("Missing or unreadable SDKSettings.json / SDKSettings.plist.")
        }

        // 2. usr/lib/libSystem.tbd
        let hasLibSystemTBD = fm.fileExists(atPath: rootURL.appendingPathComponent("usr/lib/libSystem.tbd").path)
        if !hasLibSystemTBD {
            issues.append("Missing usr/lib/libSystem.tbd.")
        }

        // 3. Swift stdlib (Swift.swiftmodule or Swift.tbd / libswiftCore.tbd)
        let swiftStdlibProbes = [
            "usr/lib/swift/Swift.swiftmodule",
            "usr/lib/swift/Swift.tbd",
            "usr/lib/swift/libswiftCore.tbd"
        ]
        let hasSwiftStdlib = swiftStdlibProbes.contains { rel in
            fm.fileExists(atPath: rootURL.appendingPathComponent(rel).path)
        }
        if !hasSwiftStdlib {
            issues.append("Missing Swift stdlib (usr/lib/swift/Swift.swiftmodule or Swift.tbd).")
        }

        // 4. UIKit.framework
        let hasUIKitFramework = fm.fileExists(
            atPath: rootURL.appendingPathComponent("System/Library/Frameworks/UIKit.framework").path
        )
        if !hasUIKitFramework {
            issues.append("Missing System/Library/Frameworks/UIKit.framework.")
        }

        // 5. SwiftUI.framework
        let hasSwiftUIFramework = fm.fileExists(
            atPath: rootURL.appendingPathComponent("System/Library/Frameworks/SwiftUI.framework").path
        )
        if !hasSwiftUIFramework {
            issues.append("Missing System/Library/Frameworks/SwiftUI.framework.")
        }

        // 6. Scan .tbd files for arm64e.x1-ios or missing arm64-ios
        var tbdFilesChecked = 0
        var tbdFilesNeedingArm64 = 0
        let resourceKeys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey]
        if let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [],
            errorHandler: nil
        ) {
            for case let fileURL as URL in enumerator {
                guard fileURL.pathExtension.lowercased() == "tbd" else { continue }
                let values = try? fileURL.resourceValues(forKeys: resourceKeys)
                if values?.isSymbolicLink == true { continue }
                guard values?.isRegularFile == true else { continue }
                guard let data = try? Data(contentsOf: fileURL),
                      let text = String(data: data, encoding: .utf8) else {
                    continue
                }
                tbdFilesChecked += 1
                if text.range(of: "arm64e", options: .caseInsensitive) != nil,
                   LCTBDTransformer.transformTBDText(text).changed {
                    tbdFilesNeedingArm64 += 1
                }
            }
        }

        let tbdNormalizedForArm64 = tbdFilesChecked > 0 && tbdFilesNeedingArm64 == 0
        if tbdFilesChecked == 0 {
            issues.append("No .tbd stub files found in SDK.")
        } else if tbdFilesNeedingArm64 > 0 {
            issues.append("\(tbdFilesNeedingArm64) of \(tbdFilesChecked) .tbd file(s) still need arm64-ios normalization (run repair).")
        }

        let diskBytes = directoryByteSize(at: rootURL, fileManager: fm)
        let isValid = hasSDKSettings
            && hasLibSystemTBD
            && hasSwiftStdlib
            && hasUIKitFramework
            && hasSwiftUIFramework
            && tbdNormalizedForArm64

        let sizeStr = ByteCountFormatter.string(fromByteCount: max(0, diskBytes), countStyle: .file)
        let summary: String
        if isValid {
            summary = "iOS \(version) SDK verified OK (\(tbdFilesChecked) .tbd stubs normalized for arm64-ios, \(sizeStr))."
        } else {
            summary = "iOS \(version) SDK has \(issues.count) issue(s): \(issues.joined(separator: " "))"
        }

        return LCSDKVerificationReport(
            version: version,
            rootPath: rootURL.path,
            isValid: isValid,
            hasSDKSettings: hasSDKSettings,
            hasLibSystemTBD: hasLibSystemTBD,
            hasSwiftStdlib: hasSwiftStdlib,
            hasUIKitFramework: hasUIKitFramework,
            hasSwiftUIFramework: hasSwiftUIFramework,
            tbdNormalizedForArm64: tbdNormalizedForArm64,
            tbdFilesChecked: tbdFilesChecked,
            tbdFilesNeedingArm64: tbdFilesNeedingArm64,
            diskBytes: diskBytes,
            issues: issues,
            summary: summary
        )
    }

    static func repairSDK(
        at rootURL: URL,
        existingSDK: LCInstalledSDK?,
        fallbackVersion: String
    ) throws -> String {
        try Task.checkCancellation()
        let fm = FileManager()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw LCSDKManagerError.notFound("SDK directory missing at \(rootURL.path).")
        }

        _ = try LCTBDTransformer.normalizeSDKDirectory(at: rootURL)
        try Task.checkCancellation()

        let installedBytes = directoryByteSize(at: rootURL, fileManager: fm)
        let refreshedSDK: LCInstalledSDK

        if let existingSDK {
            refreshedSDK = LCInstalledSDK(
                version: existingSDK.version,
                displayName: existingSDK.displayName,
                rootPath: rootURL.path,
                platformName: existingSDK.platformName,
                validDeploymentTargets: existingSDK.validDeploymentTargets,
                hasSwiftTesting: detectSwiftTesting(at: rootURL, fileManager: fm),
                tbdNormalizedForArm64: true,
                installedBytes: installedBytes,
                installedAt: existingSDK.installedAt,
                sourceKind: existingSDK.sourceKind
            )
        } else if let parsed = try? validateAndParseSDKSettings(at: rootURL, fileManager: fm) {
            refreshedSDK = LCInstalledSDK(
                version: parsed.version,
                displayName: parsed.displayName,
                rootPath: rootURL.path,
                platformName: parsed.platformName,
                validDeploymentTargets: parsed.validDeploymentTargets,
                hasSwiftTesting: parsed.hasSwiftTesting,
                tbdNormalizedForArm64: true,
                installedBytes: installedBytes,
                installedAt: Date(),
                sourceKind: "repaired"
            )
        } else {
            refreshedSDK = LCInstalledSDK(
                version: fallbackVersion,
                displayName: "iOS \(fallbackVersion) SDK",
                rootPath: rootURL.path,
                platformName: "iphoneos",
                validDeploymentTargets: [fallbackVersion],
                hasSwiftTesting: detectSwiftTesting(at: rootURL, fileManager: fm),
                tbdNormalizedForArm64: true,
                installedBytes: installedBytes,
                installedAt: Date(),
                sourceKind: "repaired"
            )
        }

        try writeMetadata(refreshedSDK, into: rootURL)
        return refreshedSDK.version
    }
}
