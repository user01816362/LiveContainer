//
//  LCAgentFileManagerTools+ReadActions.swift
//  LiveContainerSwiftUI
//
//  Read-only file manager inspection actions (`list`, `stat`, `search`).
//

import Foundation

extension LCAgentFileManagerTools {
    // MARK: - Read-Only Actions

    static func executeList(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) async -> LCAgentToolExecutionOutcome {
        let relPath = trimmedArg(args, "path")
        let recursive = args["recursive"]?.boolValue ?? false
        let maxDepth = min(max(1, args["max_depth"]?.intValue ?? 3), 12)
        let showHidden = args["show_hidden"]?.boolValue ?? false
        let sortBy = trimmedArg(args, "sort_by").lowercased()
        let effectiveSort = ["name", "size", "modified", "type"].contains(sortBy) ? sortBy : "name"
        let maxResults = min(max(1, args["max_results"]?.intValue ?? 150), 500)

        let scope: ResolvedScope
        switch await resolveScope(args: args, activeProjectId: activeProjectId, isDestination: false, ensureExists: false) {
        case .success(let resolved): scope = resolved
        case .failure(let err): return err
        }
        defer { scope.stopAccess() }

        let targetURL: URL
        do {
            targetURL = try resolveSafePath(rootURL: scope.rootURL, relativePath: relPath, allowEmpty: true)
            try validateReadableTarget(url: targetURL, relPath: relPath)
            try await requireUnlockedIfPathInsideAppOrContainer(targetURL)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        let lockedPrefixes = await collectLockedCanonicalPrefixes()

        return await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: targetURL.path, isDirectory: &isDir) else {
                return Self.errorOutcome("Path not found in \(scope.label): '\(relPath)'.")
            }
            guard isDir.boolValue else {
                return Self.errorOutcome("'\(relPath)' is a file, not a directory. Use action='stat' or app_read_file/read_file.")
            }

            struct ListEntry {
                let relPath: String
                let isDir: Bool
                let isSymlink: Bool
                let size: Int64
                let modified: Date
            }

            let canonicalTargetRoot = targetURL.resolvingSymlinksInPath().standardizedFileURL.path
            let canonicalTargetPrefix = canonicalTargetRoot.hasSuffix("/") ? canonicalTargetRoot : canonicalTargetRoot + "/"
            var entries: [ListEntry] = []
            var skippedCredentials = 0
            var skippedLocked = 0
            var hitCap = false

            func scanDirectory(_ dirURL: URL, currentDepth: Int) {
                guard !hitCap else { return }
                let options: FileManager.DirectoryEnumerationOptions = showHidden ? [] : [.skipsHiddenFiles]
                let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
                guard let children = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: keys, options: options) else {
                    return
                }
                let sortedChildren = children.sorted {
                    $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
                }
                for child in sortedChildren {
                    let name = child.lastPathComponent
                    if Self.isBlockedCredentialFileName(name) {
                        skippedCredentials += 1
                        continue
                    }
                    let vals = try? child.resourceValues(forKeys: Set(keys))
                    let isSymlink = vals?.isSymbolicLink == true
                    let childIsDir = !isSymlink && (vals?.isDirectory == true)
                    let canonicalChild = child.resolvingSymlinksInPath().standardizedFileURL.path
                    if !isSymlink, !canonicalChild.hasPrefix(canonicalTargetPrefix) {
                        continue
                    }
                    if Self.isPathInsideLockedPrefixes(canonicalChild, prefixes: lockedPrefixes) {
                        skippedLocked += 1
                        continue
                    }

                    let childRel: String
                    if isSymlink {
                        let parentRel = dirURL.standardizedFileURL.path.hasPrefix(canonicalTargetPrefix)
                            ? String(dirURL.standardizedFileURL.path.dropFirst(canonicalTargetPrefix.count))
                            : ""
                        childRel = parentRel.isEmpty ? name : "\(parentRel)/\(name)"
                    } else {
                        childRel = String(canonicalChild.dropFirst(canonicalTargetPrefix.count))
                    }

                    let size = Int64(vals?.fileSize ?? 0)
                    let modified = vals?.contentModificationDate ?? .distantPast
                    entries.append(ListEntry(
                        relPath: childRel,
                        isDir: childIsDir,
                        isSymlink: isSymlink,
                        size: size,
                        modified: modified
                    ))

                    if entries.count >= maxResults {
                        hitCap = true
                        return
                    }

                    if recursive && childIsDir && currentDepth < maxDepth {
                        scanDirectory(child, currentDepth: currentDepth + 1)
                    }
                }
            }

            scanDirectory(targetURL, currentDepth: 1)

            entries.sort { lhs, rhs in
                switch effectiveSort {
                case "size":
                    if lhs.size != rhs.size { return lhs.size > rhs.size }
                    return lhs.relPath.localizedCaseInsensitiveCompare(rhs.relPath) == .orderedAscending
                case "modified":
                    if lhs.modified != rhs.modified { return lhs.modified > rhs.modified }
                    return lhs.relPath.localizedCaseInsensitiveCompare(rhs.relPath) == .orderedAscending
                case "type":
                    if lhs.isDir != rhs.isDir { return lhs.isDir && !rhs.isDir }
                    let lExt = (lhs.relPath as NSString).pathExtension.lowercased()
                    let rExt = (rhs.relPath as NSString).pathExtension.lowercased()
                    if lExt != rExt { return lExt < rExt }
                    return lhs.relPath.localizedCaseInsensitiveCompare(rhs.relPath) == .orderedAscending
                default:
                    if lhs.isDir != rhs.isDir { return lhs.isDir && !rhs.isDir }
                    return lhs.relPath.localizedCaseInsensitiveCompare(rhs.relPath) == .orderedAscending
                }
            }

            let dateFormatter = ISO8601DateFormatter()
            dateFormatter.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime]

            let displayPath = relPath.isEmpty ? "/" : relPath
            var lines: [String] = [
                "Listing [\(scope.kind.rawValue)] \(scope.label) — '\(displayPath)' (\(entries.count) item(s)\(hitCap ? ", capped at \(maxResults)" : "")):"
            ]
            if entries.isEmpty {
                lines.append("(empty directory)")
            } else {
                for entry in entries {
                    let tag = entry.isSymlink ? "[LINK]" : (entry.isDir ? "[DIR] " : "[FILE]")
                    let sizeStr = entry.isDir ? "-" : Self.formatBytes(entry.size)
                    let modStr = entry.modified == .distantPast ? "-" : dateFormatter.string(from: entry.modified)
                    lines.append("\(tag) \(entry.relPath)\(entry.isDir ? "/" : "")  (\(sizeStr), \(modStr))")
                }
            }
            if skippedCredentials > 0 {
                lines.append("Note: skipped \(skippedCredentials) protected signing credential file(s).")
            }
            if skippedLocked > 0 {
                lines.append("Note: skipped \(skippedLocked) locked/hidden app item(s).")
            }
            return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))
        }.value
    }

    static func executeStat(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) async -> LCAgentToolExecutionOutcome {
        let relPath = trimmedArg(args, "path")
        let wantSHA256 = args["sha256"]?.boolValue ?? false

        let scope: ResolvedScope
        switch await resolveScope(args: args, activeProjectId: activeProjectId, isDestination: false, ensureExists: false) {
        case .success(let resolved): scope = resolved
        case .failure(let err): return err
        }
        defer { scope.stopAccess() }

        let targetURL: URL
        do {
            targetURL = try resolveSafePath(rootURL: scope.rootURL, relativePath: relPath, allowEmpty: true)
            try validateReadableTarget(url: targetURL, relPath: relPath)
            try await requireUnlockedIfPathInsideAppOrContainer(targetURL)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        return await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: targetURL.path, isDirectory: &isDir) else {
                return Self.errorOutcome("Path not found in \(scope.label): '\(relPath)'.")
            }

            let keys: Set<URLResourceKey> = [
                .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
                .fileSizeKey, .creationDateKey, .contentModificationDateKey
            ]
            let vals = try? targetURL.resourceValues(forKeys: keys)
            let attrs = try? fm.attributesOfItem(atPath: targetURL.path)
            let posixPerm = (attrs?[.posixPermissions] as? NSNumber)?.intValue
            let dateFormatter = ISO8601DateFormatter()
            let createdStr = (vals?.creationDate).map { dateFormatter.string(from: $0) } ?? "unknown"
            let modifiedStr = (vals?.contentModificationDate).map { dateFormatter.string(from: $0) } ?? "unknown"

            let kindLabel: String
            if vals?.isSymbolicLink == true {
                kindLabel = "symlink"
            } else if isDir.boolValue {
                kindLabel = "directory"
            } else if vals?.isRegularFile == true {
                kindLabel = "regular_file"
            } else {
                kindLabel = "other"
            }

            let sizeBytes: Int64
            var childCountLine: String? = nil
            if isDir.boolValue {
                let children = (try? fm.contentsOfDirectory(atPath: targetURL.path)) ?? []
                childCountLine = "- directChildren: \(children.count)"
                sizeBytes = Self.calculateDirectorySize(at: targetURL, maxFiles: 10_000)
            } else {
                sizeBytes = Int64(vals?.fileSize ?? (attrs?[.size] as? NSNumber)?.intValue ?? 0)
            }

            var lines: [String] = [
                "Stat [\(scope.kind.rawValue)] \(scope.label):",
                "- path: \(relPath.isEmpty ? "/" : relPath)",
                "- type: \(kindLabel)",
                "- size: \(sizeBytes) bytes (\(Self.formatBytes(sizeBytes)))"
            ]
            if let childCountLine {
                lines.append(childCountLine)
            }
            lines.append("- created: \(createdStr)")
            lines.append("- modified: \(modifiedStr)")
            if let posixPerm {
                lines.append(String(format: "- permissions: %04o", posixPerm))
            }

            let inApplications = Self.isInsideApplicationsBundleRoot(url: targetURL, scope: scope.kind, relPath: relPath)
            let isSystemRoot = Self.isProtectedSystemRoot(url: targetURL, scope: scope.kind, relPath: relPath)
            let isProtectedFile = Self.isProtectedFile(url: targetURL, scope: scope.kind, relPath: relPath)
            if inApplications || isSystemRoot || isProtectedFile {
                var flags: [String] = []
                if inApplications { flags.append("applications_read_only") }
                if isSystemRoot { flags.append("system_root") }
                if isProtectedFile { flags.append("protected_metadata") }
                lines.append("- guardrails: \(flags.joined(separator: ", "))")
            }

            if !isDir.boolValue && vals?.isRegularFile == true {
                if let magic = Self.sniffMagicHeader(at: targetURL) {
                    lines.append("- formatHint: \(magic)")
                }
                if wantSHA256 {
                    if sizeBytes > Self.maxSHA256Bytes {
                        lines.append("- sha256: skipped (file exceeds 128 MB cap)")
                    } else {
                        do {
                            let digest = try Self.streamingSHA256Hex(at: targetURL)
                            lines.append("- sha256: \(digest)")
                        } catch {
                            lines.append("- sha256: error (\(error.localizedDescription))")
                        }
                    }
                }
            }

            return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
        }.value
    }

    static func executeSearch(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) async -> LCAgentToolExecutionOutcome {
        let relPath = trimmedArg(args, "path")
        let nameQuery = trimmedArg(args, "query")
        let contentQuery = trimmedArg(args, "content_query")
        let caseSensitive = args["case_sensitive"]?.boolValue ?? false
        let maxResults = min(max(1, args["max_results"]?.intValue ?? 80), 300)

        guard !nameQuery.isEmpty || !contentQuery.isEmpty else {
            return errorOutcome("Provide at least one of 'query' (filename substring) or 'content_query' (UTF-8 text substring) for action='search'.")
        }

        let scope: ResolvedScope
        switch await resolveScope(args: args, activeProjectId: activeProjectId, isDestination: false, ensureExists: false) {
        case .success(let resolved): scope = resolved
        case .failure(let err): return err
        }
        defer { scope.stopAccess() }

        let baseURL: URL
        do {
            baseURL = try resolveSafePath(rootURL: scope.rootURL, relativePath: relPath, allowEmpty: true)
            try validateReadableTarget(url: baseURL, relPath: relPath)
            try await requireUnlockedIfPathInsideAppOrContainer(baseURL)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        let lockedPrefixes = await collectLockedCanonicalPrefixes()

        return await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: baseURL.path, isDirectory: &isDir) else {
                return Self.errorOutcome("Search root not found in \(scope.label): '\(relPath)'.")
            }

            let canonicalRoot = scope.rootURL.resolvingSymlinksInPath().standardizedFileURL.path
            let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
            let compareOptions: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]

            var results: [String] = []
            var visitedCount = 0
            var truncated = false

            func inspectURL(_ url: URL) {
                guard results.count < maxResults, visitedCount < Self.maxSearchVisitedFiles else {
                    truncated = true
                    return
                }
                let fileName = url.lastPathComponent
                if Self.isBlockedCredentialFileName(fileName) {
                    return
                }
                let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
                guard vals?.isSymbolicLink != true else { return }

                let canonical = url.resolvingSymlinksInPath().standardizedFileURL.path
                guard canonical.hasPrefix(rootPrefix) else { return }
                if Self.isPathInsideLockedPrefixes(canonical, prefixes: lockedPrefixes) { return }

                visitedCount += 1
                let itemRel = String(canonical.dropFirst(rootPrefix.count))
                let itemIsDir = vals?.isDirectory == true
                let itemIsFile = vals?.isRegularFile == true

                let nameMatches: Bool
                if nameQuery.isEmpty {
                    nameMatches = true
                } else {
                    nameMatches = fileName.range(of: nameQuery, options: compareOptions) != nil
                        || itemRel.range(of: nameQuery, options: compareOptions) != nil
                }

                if contentQuery.isEmpty {
                    if nameMatches {
                        let tag = itemIsDir ? "[DIR] " : "[FILE]"
                        let sizeSuffix = itemIsFile ? " (\(Self.formatBytes(Int64(vals?.fileSize ?? 0))))" : ""
                        results.append("\(tag) \(itemRel)\(itemIsDir ? "/" : "")\(sizeSuffix)")
                    }
                    return
                }

                guard itemIsFile && nameMatches else { return }
                let fileSize = vals?.fileSize ?? 0
                guard fileSize > 0, fileSize <= Self.maxSearchContentBytes else { return }
                guard let data = try? Data(contentsOf: url),
                      !data.prefix(2048).contains(0),
                      let text = String(data: data, encoding: .utf8) else {
                    return
                }

                let fileLines = text.replacingOccurrences(of: "\r\n", with: "\n")
                    .split(separator: "\n", omittingEmptySubsequences: false)
                for (idx, lineSub) in fileLines.enumerated() {
                    let line = String(lineSub)
                    if line.range(of: contentQuery, options: compareOptions) != nil {
                        let snippet = String(line.trimmingCharacters(in: .whitespaces).prefix(160))
                        results.append("\(itemRel):\(idx + 1): \(snippet)")
                        if results.count >= maxResults {
                            truncated = true
                            return
                        }
                    }
                }
            }

            if !isDir.boolValue {
                inspectURL(baseURL)
            } else if let enumerator = fm.enumerator(
                at: baseURL,
                includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
                options: [.skipsPackageDescendants]
            ) {
                while let nextObj = enumerator.nextObject() {
                    guard let itemURL = nextObj as? URL else { continue }
                    if results.count >= maxResults || visitedCount >= Self.maxSearchVisitedFiles {
                        truncated = true
                        break
                    }
                    let vals = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    if vals?.isSymbolicLink == true {
                        enumerator.skipDescendants()
                        continue
                    }
                    let canonical = itemURL.resolvingSymlinksInPath().standardizedFileURL.path
                    if !canonical.hasPrefix(rootPrefix) || Self.isPathInsideLockedPrefixes(canonical, prefixes: lockedPrefixes) {
                        if vals?.isDirectory == true {
                            enumerator.skipDescendants()
                        }
                        continue
                    }
                    inspectURL(itemURL)
                }
            }

            var header = "Search [\(scope.kind.rawValue)] \(scope.label) under '\(relPath.isEmpty ? "/" : relPath)'"
            var filters: [String] = []
            if !nameQuery.isEmpty { filters.append("query='\(nameQuery)'") }
            if !contentQuery.isEmpty { filters.append("content_query='\(contentQuery)'") }
            header += " (\(filters.joined(separator: ", "))) — \(results.count) match(es)\(truncated ? " [truncated]" : ""):"

            if results.isEmpty {
                return LCAgentToolExecutionOutcome(content: "\(header)\n(no matches)")
            }
            return LCAgentToolExecutionOutcome(
                content: LCAgentToolRegistry.truncateOutput(([header] + results).joined(separator: "\n"))
            )
        }.value
    }
}
