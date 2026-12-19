//
//  LCStudioIncrementalCache.swift
//  LiveContainerSwiftUI
//
//  SHA-256 content-hash incremental `.o` cache at `<project>/.build/incremental-manifest.json`.
//  Tracks per-source digests, local `#include`/`#import` header graphs, flags, and SDK versions.
//

import CryptoKit
import Foundation

struct LCIncrementalObjectEntry: Codable, Equatable, Sendable {
    let relativePath: String
    let contentSHA256: String
    let headerHashes: [String: String]
    let flagsHash: String
    let sdkVersion: String
    let objectRelPath: String
    let updatedAt: Date
}

struct LCIncrementalManifest: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    var schemaVersion: Int = Self.currentSchemaVersion
    var entries: [String: LCIncrementalObjectEntry] = [:]
}

struct LCIncrementalCompilePlan: Sendable {
    let filesToCompile: [URL]
    let cachedObjectURLs: [URL]
    let allObjectURLs: [URL]
    let objectURLByRelativePath: [String: URL]
    let pendingEntriesByRelativePath: [String: LCIncrementalObjectEntry]
    let activeRelativePaths: Set<String>
    let cachedCount: Int
    let compileCount: Int
}

enum LCStudioIncrementalCache: Sendable {
    static let manifestRelativePath = ".build/incremental-manifest.json"
    static let swiftWMOCacheKey = "__swift_wmo__"

    static func manifestURL(in projectDir: URL) -> URL {
        projectDir.appendingPathComponent(".build", isDirectory: true)
            .appendingPathComponent("incremental-manifest.json")
    }

    static func loadManifest(in projectDir: URL, fileManager fm: FileManager = .default) -> LCIncrementalManifest {
        let url = manifestURL(in: projectDir)
        guard fm.fileExists(atPath: url.path), let data = try? Data(contentsOf: url) else {
            return LCIncrementalManifest()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode(LCIncrementalManifest.self, from: data),
              decoded.schemaVersion == LCIncrementalManifest.currentSchemaVersion else {
            return LCIncrementalManifest()
        }
        return decoded
    }

    static func saveManifest(_ manifest: LCIncrementalManifest, in projectDir: URL, fileManager fm: FileManager = .default) throws {
        let url = manifestURL(in: projectDir)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: url, options: .atomic)
    }

    static func clearCache(in projectDir: URL, fileManager fm: FileManager = .default) {
        let buildDir = projectDir.appendingPathComponent(".build", isDirectory: true)
        try? fm.removeItem(at: manifestURL(in: projectDir))
        try? fm.removeItem(at: buildDir.appendingPathComponent("obj", isDirectory: true))
    }

    // MARK: - Per-File Incremental Planning

    static func planPerFileCompilation(
        sourceFiles: [URL],
        projectDir: URL,
        objDir: URL,
        flagsHash: String,
        sdkVersion: String,
        clean: Bool,
        extraHeaderDirs: [URL] = [],
        bridgingHeaderURL: URL? = nil,
        fileManager fm: FileManager = .default
    ) -> LCIncrementalCompilePlan {
        let existing = clean ? LCIncrementalManifest() : loadManifest(in: projectDir, fileManager: fm)
        let bridgingHashes: [String: String] = bridgingHeaderURL.map {
            collectLocalHeaderHashes(startingAt: $0, includeSelf: true, projectDir: projectDir, extraHeaderDirs: extraHeaderDirs, fileManager: fm)
        } ?? [:]

        var filesToCompile: [URL] = []
        var cachedObjectURLs: [URL] = []
        var allObjectURLs: [URL] = []
        var objectURLByRelativePath: [String: URL] = [:]
        var pendingEntries: [String: LCIncrementalObjectEntry] = [:]
        var activePaths = Set<String>()

        for sourceURL in sourceFiles {
            let relPath = relativePath(of: sourceURL, inside: projectDir)
            activePaths.insert(relPath)

            let objName = deterministicObjectFilename(forRelativePath: relPath)
            let objRelPath = ".build/obj/\(objName)"
            let objURL = objDir.appendingPathComponent(objName)
            objectURLByRelativePath[relPath] = objURL
            allObjectURLs.append(objURL)

            let contentHash = (try? sha256Hex(ofFileAt: sourceURL)) ?? ""
            var headerHashes = collectLocalHeaderHashes(
                startingAt: sourceURL,
                includeSelf: false,
                projectDir: projectDir,
                extraHeaderDirs: extraHeaderDirs,
                fileManager: fm
            )
            if sourceURL.pathExtension.lowercased() == "swift" {
                for (k, v) in bridgingHashes { headerHashes[k] = v }
            }

            let entry = LCIncrementalObjectEntry(
                relativePath: relPath,
                contentSHA256: contentHash,
                headerHashes: headerHashes,
                flagsHash: flagsHash,
                sdkVersion: sdkVersion,
                objectRelPath: objRelPath,
                updatedAt: Date()
            )
            pendingEntries[relPath] = entry

            if !clean, !contentHash.isEmpty,
               let prior = existing.entries[relPath],
               prior.contentSHA256 == contentHash,
               prior.headerHashes == headerHashes,
               prior.flagsHash == flagsHash,
               prior.sdkVersion == sdkVersion,
               prior.objectRelPath == objRelPath,
               isNonEmptyFile(at: objURL, fileManager: fm) {
                cachedObjectURLs.append(objURL)
            } else {
                filesToCompile.append(sourceURL)
            }
        }

        return LCIncrementalCompilePlan(
            filesToCompile: filesToCompile,
            cachedObjectURLs: cachedObjectURLs,
            allObjectURLs: allObjectURLs,
            objectURLByRelativePath: objectURLByRelativePath,
            pendingEntriesByRelativePath: pendingEntries,
            activeRelativePaths: activePaths,
            cachedCount: cachedObjectURLs.count,
            compileCount: filesToCompile.count
        )
    }

    // MARK: - Whole-Module Swift Cache Evaluation

    static func evaluateSwiftWMOCache(
        swiftFiles: [URL],
        projectDir: URL,
        objectURL: URL,
        flagsHash: String,
        sdkVersion: String,
        clean: Bool,
        extraHeaderDirs: [URL] = [],
        bridgingHeaderURL: URL? = nil,
        fileManager fm: FileManager = .default
    ) -> (isHit: Bool, entry: LCIncrementalObjectEntry) {
        var hasher = SHA256()
        for file in swiftFiles.sorted(by: { $0.path < $1.path }) {
            let rel = relativePath(of: file, inside: projectDir)
            let digest = (try? sha256Hex(ofFileAt: file)) ?? ""
            hasher.update(data: Data("\(rel)\0\(digest)\n".utf8))
        }
        let headerHashes: [String: String] = bridgingHeaderURL.map {
            collectLocalHeaderHashes(startingAt: $0, includeSelf: true, projectDir: projectDir, extraHeaderDirs: extraHeaderDirs, fileManager: fm)
        } ?? [:]

        let entry = LCIncrementalObjectEntry(
            relativePath: swiftWMOCacheKey,
            contentSHA256: hexString(from: hasher.finalize()),
            headerHashes: headerHashes,
            flagsHash: flagsHash,
            sdkVersion: sdkVersion,
            objectRelPath: relativePath(of: objectURL, inside: projectDir),
            updatedAt: Date()
        )
        guard !clean else { return (false, entry) }

        let manifest = loadManifest(in: projectDir, fileManager: fm)
        let isHit = manifest.entries[swiftWMOCacheKey].map { prior in
            prior.contentSHA256 == entry.contentSHA256
                && prior.headerHashes == entry.headerHashes
                && prior.flagsHash == entry.flagsHash
                && prior.sdkVersion == entry.sdkVersion
                && prior.objectRelPath == entry.objectRelPath
                && isNonEmptyFile(at: objectURL, fileManager: fm)
        } ?? false
        return (isHit, entry)
    }

    static func commitEntries(
        _ newEntries: [LCIncrementalObjectEntry],
        retaining activeKeys: Set<String>? = nil,
        in projectDir: URL,
        fileManager fm: FileManager = .default
    ) {
        var manifest = loadManifest(in: projectDir, fileManager: fm)
        if let activeKeys {
            for (key, old) in manifest.entries where !activeKeys.contains(key) {
                let stale = projectDir.appendingPathComponent(old.objectRelPath)
                if stale.path.contains("/.build/obj/") { try? fm.removeItem(at: stale) }
                manifest.entries.removeValue(forKey: key)
            }
        }
        for entry in newEntries { manifest.entries[entry.relativePath] = entry }
        try? saveManifest(manifest, in: projectDir, fileManager: fm)
    }

    // MARK: - Local Header Dependency Scanning

    static func collectLocalHeaderHashes(
        startingAt fileURL: URL,
        includeSelf: Bool,
        projectDir: URL,
        extraHeaderDirs: [URL],
        fileManager fm: FileManager
    ) -> [String: String] {
        let baseDirs = [
            projectDir,
            projectDir.appendingPathComponent("Sources", isDirectory: true),
            projectDir.appendingPathComponent("Headers", isDirectory: true),
            projectDir.appendingPathComponent("include", isDirectory: true),
            projectDir.appendingPathComponent("Include", isDirectory: true),
        ] + extraHeaderDirs

        var visited = Set<String>()
        var hashes: [String: String] = [:]
        var queue: [(url: URL, depth: Int)] = [(fileURL, 0)]

        if includeSelf {
            visited.insert(fileURL.standardizedFileURL.path)
            if let digest = try? sha256Hex(ofFileAt: fileURL) {
                hashes[relativePath(of: fileURL, inside: projectDir)] = digest
            }
        }

        var cursor = 0
        while cursor < queue.count {
            let (current, depth) = queue[cursor]
            cursor += 1
            guard depth < 8 else { continue }
            let searchDirs = [current.deletingLastPathComponent()] + baseDirs
            for inc in extractQuotedIncludes(from: current) {
                guard let resolved = resolveHeader(named: inc, in: searchDirs, fileManager: fm),
                      visited.insert(resolved.standardizedFileURL.path).inserted else { continue }
                if let digest = try? sha256Hex(ofFileAt: resolved) {
                    hashes[relativePath(of: resolved, inside: projectDir)] = digest
                }
                queue.append((resolved, depth + 1))
            }
        }
        return hashes
    }

    private static func extractQuotedIncludes(from fileURL: URL) -> [String] {
        guard let data = try? Data(contentsOf: fileURL),
              data.count <= 2 * 1024 * 1024,
              let text = String(data: data, encoding: .utf8) else { return [] }
        var includes: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("#") else { continue }
            let afterHash = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
            let tail: Substring
            if afterHash.hasPrefix("include") { tail = afterHash.dropFirst(7) }
            else if afterHash.hasPrefix("import") { tail = afterHash.dropFirst(6) }
            else { continue }
            let spec = tail.trimmingCharacters(in: .whitespaces)
            guard spec.hasPrefix("\""), let end = spec.dropFirst().firstIndex(of: "\"") else { continue }
            let name = String(spec[spec.index(after: spec.startIndex)..<end])
            if !name.isEmpty && !name.contains("\0") { includes.append(name) }
        }
        return includes
    }

    private static func resolveHeader(named name: String, in dirs: [URL], fileManager fm: FileManager) -> URL? {
        for dir in dirs {
            let candidate = dir.appendingPathComponent(name).standardizedFileURL
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
                return candidate
            }
        }
        return nil
    }

    // MARK: - Hashing & Path Helpers

    static func hashFlags(_ flags: [String]) -> String {
        sha256Hex(of: Data(flags.joined(separator: "\0").utf8))
    }

    static func sha256Hex(of data: Data) -> String {
        hexString(from: SHA256.hash(data: data))
    }

    static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 65_536) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hexString(from: hasher.finalize())
    }

    static func relativePath(of fileURL: URL, inside projectDir: URL) -> String {
        let root = projectDir.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        let path = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : fileURL.lastPathComponent
    }

    private static func deterministicObjectFilename(forRelativePath relPath: String) -> String {
        let base = URL(fileURLWithPath: relPath).deletingPathExtension().lastPathComponent
        let clean = base.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: "_")
        let safeBase = clean.isEmpty ? "unit" : String(clean.prefix(40))
        return "\(safeBase)-\(sha256Hex(of: Data(relPath.utf8)).prefix(10)).o"
    }

    private static func isNonEmptyFile(at url: URL, fileManager fm: FileManager) -> Bool {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value else { return false }
        return size > 0
    }

    private static func hexString(from digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
