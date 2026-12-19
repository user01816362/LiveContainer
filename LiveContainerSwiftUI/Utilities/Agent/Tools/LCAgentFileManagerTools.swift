//
//  LCAgentFileManagerTools.swift
//  LiveContainerSwiftUI
//
//  Unified Filza-style file & archive manager tool (`lc_file_manager`) across
//  LiveContainer scopes (`documents`, `app_group`, `app_data`, `studio`, `modules`, `tmp`)
//  with strict component-by-component canonical containment, symlink escape rejection,
//  system-root/Applications/protected-file/signing-credential blocks, locked-app &
//  container-UUID guards, and automatic Modules/Studio store refresh.
//

import Foundation
import CryptoKit

enum LCAgentFileManagerTools {
    private static let maxSHA256Bytes: Int64 = 128 * 1024 * 1024
    private static let maxBase64WriteBytes = 4 * 1024 * 1024
    private static let maxEditFileBytes = 4 * 1024 * 1024
    private static let maxSearchContentBytes = 1 * 1024 * 1024
    private static let maxSearchVisitedFiles = 4_000
    private static let maxZipInputs = 64
    private static let disabledSuffix = ".disabled"

    private static let protectedRelativeRoots: Set<String> = [
        "applications",
        "data",
        "data/application",
        "data/appgroup",
        "modules",
        "studioprojects",
        "studiosdks",
        "agentdata",
        "dumps"
    ]

    private static let protectedFileNames: Set<String> = [
        "lccontainerinfo.plist",
        "lcappinfo.plist",
        "moduleloader.dylib",
        "tweakloader.dylib",
        "moduleinfo.plist",
        "tweakinfo.plist"
    ]

    private static let safeExtractOptions: LCArchiveExtractOptions = [
        .skipUnsafeLinks,
        .stripLeadingSlashes,
        .normalizePermissions
    ]

    private enum ScopeKind: String, Sendable {
        case documents
        case appGroup = "app_group"
        case appData = "app_data"
        case studio
        case modules
        case tmp
    }

    private struct ResolvedScope: Sendable {
        let kind: ScopeKind
        let rootURL: URL
        let label: String
        let studioProjectId: String?
        let stopAccess: @Sendable () -> Void
    }

    private enum Resolution<T: Sendable>: Sendable {
        case success(T)
        case failure(LCAgentToolExecutionOutcome)
    }

    // MARK: - Tool Definition

    static let toolDefinition = LCAgentToolDefinition(
        name: "lc_file_manager",
        description: "Unified Filza-style file & archive manager across LiveContainer scopes ('documents', 'app_group', 'app_data', 'studio', 'modules', 'tmp'). Read-only actions: 'list', 'stat' (optional streaming sha256 <=128MB), 'search' (filename/content). Mutating actions: 'mkdir', 'write' (UTF-8 or base64 <=4MB, optional preserve_plist_format), 'edit' (exact search/replace with diff), 'rename', 'move', 'copy', 'delete' (confirm=true), 'zip', 'unzip'. Strictly enforces sandbox containment, blocks symlinks/signing credentials/system roots/Applications mutations/protected metadata, and enforces locked-app guards.",
        inputSchema: schema(
            properties: [
                "action": enumProp(
                    ["list", "stat", "search", "mkdir", "write", "edit", "rename", "move", "copy", "delete", "zip", "unzip"],
                    "File manager action to execute."
                ),
                "scope": enumProp(
                    ["documents", "app_group", "app_data", "studio", "modules", "tmp"],
                    "Source/target root scope (default 'documents')."
                ),
                "path": prop("string", "Relative path inside 'scope' (default '' for root on list/stat/search)."),
                "paths": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "description": .string("Array of relative source paths inside 'scope' for action='zip' (max 64).")
                ]),
                "bundle_id": prop("string", "Installed app bundle ID or folder name when scope='app_data'."),
                "name": prop("string", "Installed app display name fallback when scope='app_data'."),
                "container_folder_name": prop("string", "Optional data container folderName or display name when scope='app_data' (defaults to active container)."),
                "project_id": prop("string", "Studio project ID when scope='studio' (defaults to active project)."),
                "destination_scope": enumProp(
                    ["documents", "app_group", "app_data", "studio", "modules", "tmp"],
                    "Destination scope for 'move', 'copy', 'zip', or 'unzip' (defaults to 'scope')."
                ),
                "destination_path": prop("string", "Destination relative path inside 'destination_scope' for 'move', 'copy', 'zip', or 'unzip'."),
                "destination_bundle_id": prop("string", "Optional installed app bundle ID when destination_scope='app_data' (defaults to bundle_id)."),
                "destination_name": prop("string", "Optional installed app display name when destination_scope='app_data' (defaults to name)."),
                "destination_container_folder_name": prop("string", "Optional container folderName/name when destination_scope='app_data'."),
                "destination_project_id": prop("string", "Optional Studio project ID when destination_scope='studio' (defaults to project_id/active project)."),
                "recursive": prop("boolean", "Recurse subdirectories for action='list' (default false)."),
                "max_depth": prop("integer", "Maximum recursion depth for action='list' when recursive=true (default 3, max 12)."),
                "show_hidden": prop("boolean", "Include dot-prefixed hidden items for action='list' (default false)."),
                "sort_by": enumProp(["name", "size", "modified", "type"], "Sort order for action='list' (default 'name')."),
                "max_results": prop("integer", "Maximum results for 'list' (default 150, max 500) or 'search' (default 80, max 300)."),
                "sha256": prop("boolean", "Compute streaming SHA-256 digest in action='stat' for regular files <= 128 MB (default false)."),
                "query": prop("string", "Filename substring filter for action='search'."),
                "content_query": prop("string", "UTF-8 file content substring filter for action='search' (files <= 1 MB)."),
                "case_sensitive": prop("boolean", "Match case-sensitively in action='search' (default false)."),
                "content": prop("string", "UTF-8 text content for action='write'."),
                "base64_content": prop("string", "Base64-encoded binary content for action='write' (decoded size <= 4 MB)."),
                "preserve_plist_format": prop("boolean", "Parse XML plist and preserve existing binary/XML format in action='write' (default false)."),
                "overwrite": prop("boolean", "Allow overwriting an existing destination ('write' default true; 'move'/'copy'/'zip'/'unzip' default false and require confirm=true when target exists)."),
                "old_text": prop("string", "Exact existing text to replace for action='edit'."),
                "new_text": prop("string", "Replacement text for action='edit'."),
                "replace_all": prop("boolean", "Replace all occurrences in action='edit' (default false requires unique match)."),
                "new_name": prop("string", "New single-component filename/folder name for action='rename'."),
                "confirm": prop("boolean", "Required true for action='delete' and when overwriting existing targets in 'move', 'copy', 'zip', or 'unzip'.")
            ],
            required: ["action"]
        ),
        executionMode: .serialMutating,
        group: .core,
        deferLoading: false
    )

    // MARK: - Execution Dispatcher

    static func execute(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action'.")
        }

        switch action {
        case "list":
            return await executeList(args: args, activeProjectId: activeProjectId)
        case "stat":
            return await executeStat(args: args, activeProjectId: activeProjectId)
        case "search":
            return await executeSearch(args: args, activeProjectId: activeProjectId)
        case "mkdir":
            return await executeMkdir(args: args, activeProjectId: activeProjectId)
        case "write":
            return await executeWrite(args: args, activeProjectId: activeProjectId)
        case "edit":
            return await executeEdit(args: args, activeProjectId: activeProjectId)
        case "rename":
            return await executeRename(args: args, activeProjectId: activeProjectId)
        case "move":
            return await executeMoveOrCopy(args: args, activeProjectId: activeProjectId, isMove: true)
        case "copy":
            return await executeMoveOrCopy(args: args, activeProjectId: activeProjectId, isMove: false)
        case "delete":
            return await executeDelete(args: args, activeProjectId: activeProjectId)
        case "zip":
            return await executeZip(args: args, activeProjectId: activeProjectId)
        case "unzip":
            return await executeUnzip(args: args, activeProjectId: activeProjectId)
        default:
            return errorOutcome(
                "Invalid action '\(action)'. Allowed actions: list, stat, search, mkdir, write, edit, rename, move, copy, delete, zip, unzip."
            )
        }
    }

    // MARK: - Read-Only Actions

    private static func executeList(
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

    private static func executeStat(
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

    private static func executeSearch(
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

    // MARK: - Mutating Actions

    private static func executeMkdir(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) async -> LCAgentToolExecutionOutcome {
        let relPath = trimmedArg(args, "path")
        guard !relPath.isEmpty else {
            return errorOutcome("Missing required parameter 'path' for action='mkdir'.")
        }

        let scope: ResolvedScope
        switch await resolveScope(args: args, activeProjectId: activeProjectId, isDestination: false, ensureExists: true) {
        case .success(let resolved): scope = resolved
        case .failure(let err): return err
        }
        defer { scope.stopAccess() }

        let targetURL: URL
        do {
            targetURL = try resolveSafePath(rootURL: scope.rootURL, relativePath: relPath, allowEmpty: false)
            try validateMutableTarget(url: targetURL, scope: scope.kind, relPath: relPath, allowSystemRootChildCreation: true)
            try await requireUnlockedIfPathInsideAppOrContainer(targetURL)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        let result: LCAgentToolExecutionOutcome = await Task.detached(priority: .userInitiated) {
            do {
                let fm = FileManager.default
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: targetURL.path, isDirectory: &isDir) {
                    if isDir.boolValue {
                        return LCAgentToolExecutionOutcome(content: "Directory '\(relPath)' already exists in [\(scope.kind.rawValue)] \(scope.label).")
                    }
                    return Self.errorOutcome("A file already exists at '\(relPath)'.")
                }
                try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
                _ = try Self.resolveSafePath(rootURL: scope.rootURL, relativePath: relPath, allowEmpty: false)
                return LCAgentToolExecutionOutcome(content: "Created directory '\(relPath)' in [\(scope.kind.rawValue)] \(scope.label).")
            } catch {
                return Self.errorOutcome("Failed to create directory '\(relPath)': \(error.localizedDescription)")
            }
        }.value

        if !result.isError {
            await notifyPostMutation(scope: scope, touchedURLs: [targetURL])
        }
        return result
    }

    private static func executeWrite(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) async -> LCAgentToolExecutionOutcome {
        let relPath = trimmedArg(args, "path")
        guard !relPath.isEmpty else {
            return errorOutcome("Missing required parameter 'path' for action='write'.")
        }

        let utf8Content = args["content"]?.stringValue
        let base64Content = args["base64_content"]?.stringValue
        guard (utf8Content != nil) != (base64Content != nil) else {
            return errorOutcome("Provide exactly one of 'content' (UTF-8 string) or 'base64_content' (base64 string <= 4 MB) for action='write'.")
        }

        let preservePlistFormat = args["preserve_plist_format"]?.boolValue ?? false
        let overwrite = args["overwrite"]?.boolValue ?? true
        if preservePlistFormat && base64Content != nil {
            return errorOutcome("'preserve_plist_format' is only supported with UTF-8 XML plist 'content', not 'base64_content'.")
        }

        var decodedBinaryData: Data? = nil
        if let base64Content {
            let cleaned = base64Content.filter { !$0.isWhitespace && !$0.isNewline }
            guard let data = Data(base64Encoded: cleaned) else {
                return errorOutcome("Invalid base64 payload in 'base64_content'.")
            }
            guard data.count <= maxBase64WriteBytes else {
                return errorOutcome("Decoded 'base64_content' (\(formatBytes(Int64(data.count)))) exceeds the 4 MB limit.")
            }
            decodedBinaryData = data
        }

        let scope: ResolvedScope
        switch await resolveScope(args: args, activeProjectId: activeProjectId, isDestination: false, ensureExists: true) {
        case .success(let resolved): scope = resolved
        case .failure(let err): return err
        }
        defer { scope.stopAccess() }

        let targetURL: URL
        do {
            targetURL = try resolveSafePath(rootURL: scope.rootURL, relativePath: relPath, allowEmpty: false)
            try validateMutableTarget(url: targetURL, scope: scope.kind, relPath: relPath, allowSystemRootChildCreation: false)
            try await requireUnlockedIfPathInsideAppOrContainer(targetURL)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        let finalBinaryData = decodedBinaryData
        let outcome: LCAgentToolExecutionOutcome = await Task.detached(priority: .userInitiated) {
            do {
                let fm = FileManager.default
                var isDir: ObjCBool = false
                let existed = fm.fileExists(atPath: targetURL.path, isDirectory: &isDir)
                if existed && isDir.boolValue {
                    return Self.errorOutcome("Cannot overwrite directory '\(relPath)' as a file.")
                }
                if existed && !overwrite {
                    return Self.errorOutcome("File '\(relPath)' already exists and overwrite=false.")
                }

                let parentDir = targetURL.deletingLastPathComponent()
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                let verifiedURL = try Self.resolveSafePath(rootURL: scope.rootURL, relativePath: relPath, allowEmpty: false)

                if let binaryData = finalBinaryData {
                    try binaryData.write(to: verifiedURL, options: .atomic)
                    let digest = SHA256.hash(data: binaryData).map { String(format: "%02x", $0) }.joined()
                    let verb = existed ? "Overwrote" : "Wrote"
                    return LCAgentToolExecutionOutcome(
                        content: "\(verb) binary file '\(relPath)' in [\(scope.kind.rawValue)] \(scope.label) (\(binaryData.count) bytes, sha256=\(digest))."
                    )
                }

                guard let content = utf8Content else {
                    return Self.errorOutcome("Missing 'content'.")
                }
                let oldText: String
                var formatNote = ""
                if preservePlistFormat {
                    var writeFormatRaw = PropertyListSerialization.PropertyListFormat.xml.rawValue
                    if existed {
                        let existingDoc = try LCFileExplorerService.loadPlistDocument(
                            at: verifiedURL,
                            rootURL: scope.rootURL,
                            needsSecurityScope: false
                        )
                        writeFormatRaw = existingDoc.writeFormatRaw
                        oldText = existingDoc.rawText.utf8.count <= 512 * 1024 ? existingDoc.rawText : ""
                    } else {
                        oldText = ""
                    }
                    try LCFileExplorerService.savePlistXML(
                        content,
                        to: verifiedURL,
                        rootURL: scope.rootURL,
                        needsSecurityScope: false,
                        writeFormatRaw: writeFormatRaw
                    )
                    let fmtLabel = (PropertyListSerialization.PropertyListFormat(rawValue: writeFormatRaw) == .xml) ? "XML plist" : "binary plist"
                    formatNote = " [\(fmtLabel)]"
                } else {
                    if existed,
                       let oldData = try? Data(contentsOf: verifiedURL),
                       oldData.count <= 512 * 1024,
                       let decoded = String(data: oldData, encoding: .utf8) {
                        oldText = decoded
                    } else {
                        oldText = ""
                    }
                    try content.write(to: verifiedURL, atomically: true, encoding: .utf8)
                }

                let diff = LCAgentCheckpointStore.computeUnifiedDiff(
                    oldText: oldText,
                    newText: content,
                    filePath: relPath
                )
                let verb = existed ? "Updated" : "Created"
                var body = "\(verb) '\(relPath)'\(formatNote) in [\(scope.kind.rawValue)] \(scope.label) (\(content.utf8.count) bytes, +\(diff.addedLines) / -\(diff.removedLines) lines)."
                if !diff.diffPreview.isEmpty {
                    body += "\n\n```diff\n\(diff.diffPreview)\n```"
                }
                return LCAgentToolExecutionOutcome(
                    content: LCAgentToolRegistry.truncateOutput(body),
                    fileChange: scope.kind == .studio ? diff : nil
                )
            } catch {
                return Self.errorOutcome("Failed to write '\(relPath)': \(error.localizedDescription)")
            }
        }.value

        if !outcome.isError {
            await notifyPostMutation(scope: scope, touchedURLs: [targetURL])
        }
        return outcome
    }

    private static func executeEdit(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) async -> LCAgentToolExecutionOutcome {
        let relPath = trimmedArg(args, "path")
        guard !relPath.isEmpty else {
            return errorOutcome("Missing required parameter 'path' for action='edit'.")
        }
        guard let oldText = args["old_text"]?.stringValue, !oldText.isEmpty else {
            return errorOutcome("Missing non-empty 'old_text' for action='edit'.")
        }
        guard let newText = args["new_text"]?.stringValue else {
            return errorOutcome("Missing required parameter 'new_text' for action='edit'.")
        }
        let replaceAll = args["replace_all"]?.boolValue ?? false

        let scope: ResolvedScope
        switch await resolveScope(args: args, activeProjectId: activeProjectId, isDestination: false, ensureExists: false) {
        case .success(let resolved): scope = resolved
        case .failure(let err): return err
        }
        defer { scope.stopAccess() }

        let targetURL: URL
        do {
            targetURL = try resolveSafePath(rootURL: scope.rootURL, relativePath: relPath, allowEmpty: false)
            try validateMutableTarget(url: targetURL, scope: scope.kind, relPath: relPath, allowSystemRootChildCreation: false)
            try await requireUnlockedIfPathInsideAppOrContainer(targetURL)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        let outcome: LCAgentToolExecutionOutcome = await Task.detached(priority: .userInitiated) {
            do {
                let fm = FileManager.default
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: targetURL.path, isDirectory: &isDir), !isDir.boolValue else {
                    return Self.errorOutcome("Regular file not found in \(scope.label): '\(relPath)'.")
                }
                let data = try Data(contentsOf: targetURL)
                guard data.count <= Self.maxEditFileBytes else {
                    return Self.errorOutcome("File '\(relPath)' exceeds the 4 MB edit limit.")
                }
                guard let current = String(data: data, encoding: .utf8) else {
                    return Self.errorOutcome("File '\(relPath)' is not valid UTF-8 text.")
                }

                var matchRanges: [Range<String.Index>] = []
                var cursor = current.startIndex
                while cursor < current.endIndex,
                      let found = current.range(of: oldText, range: cursor..<current.endIndex) {
                    matchRanges.append(found)
                    cursor = found.upperBound
                }

                guard !matchRanges.isEmpty else {
                    return Self.errorOutcome("old_text was not found in '\(relPath)'.")
                }
                if matchRanges.count > 1 && !replaceAll {
                    return Self.errorOutcome("old_text matched \(matchRanges.count) times in '\(relPath)'. Provide more surrounding context or set replace_all=true.")
                }

                let updated: String
                if replaceAll {
                    updated = current.replacingOccurrences(of: oldText, with: newText)
                } else {
                    var copy = current
                    copy.replaceSubrange(matchRanges[0], with: newText)
                    updated = copy
                }

                try updated.write(to: targetURL, atomically: true, encoding: .utf8)
                let diff = LCAgentCheckpointStore.computeUnifiedDiff(
                    oldText: current,
                    newText: updated,
                    filePath: relPath
                )
                let replacements = replaceAll ? matchRanges.count : 1
                var body = "Edited '\(relPath)' in [\(scope.kind.rawValue)] \(scope.label) (\(replacements) replacement(s), +\(diff.addedLines) / -\(diff.removedLines) lines)."
                if !diff.diffPreview.isEmpty {
                    body += "\n\n```diff\n\(diff.diffPreview)\n```"
                }
                return LCAgentToolExecutionOutcome(
                    content: LCAgentToolRegistry.truncateOutput(body),
                    fileChange: scope.kind == .studio ? diff : nil
                )
            } catch {
                return Self.errorOutcome("Failed to edit '\(relPath)': \(error.localizedDescription)")
            }
        }.value

        if !outcome.isError {
            await notifyPostMutation(scope: scope, touchedURLs: [targetURL])
        }
        return outcome
    }

    private static func executeRename(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) async -> LCAgentToolExecutionOutcome {
        let relPath = trimmedArg(args, "path")
        let newName = trimmedArg(args, "new_name")
        guard !relPath.isEmpty else {
            return errorOutcome("Missing required parameter 'path' for action='rename'.")
        }
        guard isSafeSingleComponent(newName) else {
            return errorOutcome("Provide a valid single-component 'new_name' for action='rename'.")
        }

        let scope: ResolvedScope
        switch await resolveScope(args: args, activeProjectId: activeProjectId, isDestination: false, ensureExists: false) {
        case .success(let resolved): scope = resolved
        case .failure(let err): return err
        }
        defer { scope.stopAccess() }

        let parentRel = (relPath as NSString).deletingLastPathComponent
        let destRel = (parentRel.isEmpty || parentRel == ".") ? newName : "\(parentRel)/\(newName)"

        let sourceURL: URL
        let destURL: URL
        do {
            sourceURL = try resolveSafePath(rootURL: scope.rootURL, relativePath: relPath, allowEmpty: false)
            destURL = try resolveSafePath(rootURL: scope.rootURL, relativePath: destRel, allowEmpty: false)
            try validateDestructiveSource(url: sourceURL, scope: scope.kind, relPath: relPath)
            try validateMutableTarget(url: destURL, scope: scope.kind, relPath: destRel, allowSystemRootChildCreation: false)
            try await requireUnlockedIfPathInsideAppOrContainer(sourceURL)
            try await requireUnlockedIfPathInsideAppOrContainer(destURL)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        let outcome: LCAgentToolExecutionOutcome = await Task.detached(priority: .userInitiated) {
            do {
                let fm = FileManager.default
                guard fm.fileExists(atPath: sourceURL.path) else {
                    return Self.errorOutcome("Source path not found in \(scope.label): '\(relPath)'.")
                }
                if fm.fileExists(atPath: destURL.path) {
                    return Self.errorOutcome("Destination '\(destRel)' already exists in \(scope.label).")
                }
                try Self.ensureTreeContainsNoCredentialsOrProtectedFiles(at: sourceURL, scope: scope.kind, checkProtected: true)
                try fm.moveItem(at: sourceURL, to: destURL)
                return LCAgentToolExecutionOutcome(
                    content: "Renamed '\(relPath)' -> '\(destRel)' in [\(scope.kind.rawValue)] \(scope.label)."
                )
            } catch {
                return Self.errorOutcome("Rename failed: \(error.localizedDescription)")
            }
        }.value

        if !outcome.isError {
            await notifyPostMutation(scope: scope, touchedURLs: [sourceURL, destURL])
        }
        return outcome
    }

    private static func executeMoveOrCopy(
        args: [String: LCJSONValue],
        activeProjectId: String?,
        isMove: Bool
    ) async -> LCAgentToolExecutionOutcome {
        let verb = isMove ? "move" : "copy"
        let srcRel = trimmedArg(args, "path")
        let dstRel = trimmedArg(args, "destination_path")
        let overwrite = args["overwrite"]?.boolValue ?? false
        let confirm = args["confirm"]?.boolValue ?? false

        guard !srcRel.isEmpty else {
            return errorOutcome("Missing required parameter 'path' for action='\(verb)'.")
        }
        guard !dstRel.isEmpty else {
            return errorOutcome("Missing required parameter 'destination_path' for action='\(verb)'.")
        }

        let srcScope: ResolvedScope
        switch await resolveScope(args: args, activeProjectId: activeProjectId, isDestination: false, ensureExists: false) {
        case .success(let resolved): srcScope = resolved
        case .failure(let err): return err
        }
        defer { srcScope.stopAccess() }

        let dstScope: ResolvedScope
        switch await resolveScope(args: args, activeProjectId: activeProjectId, isDestination: true, ensureExists: true) {
        case .success(let resolved): dstScope = resolved
        case .failure(let err): return err
        }
        defer { dstScope.stopAccess() }

        let sourceURL: URL
        let destURL: URL
        do {
            sourceURL = try resolveSafePath(rootURL: srcScope.rootURL, relativePath: srcRel, allowEmpty: false)
            destURL = try resolveSafePath(rootURL: dstScope.rootURL, relativePath: dstRel, allowEmpty: false)
            if isMove {
                try validateDestructiveSource(url: sourceURL, scope: srcScope.kind, relPath: srcRel)
            } else {
                try validateReadableTarget(url: sourceURL, relPath: srcRel)
            }
            try validateMutableTarget(url: destURL, scope: dstScope.kind, relPath: dstRel, allowSystemRootChildCreation: false)
            try await requireUnlockedIfPathInsideAppOrContainer(sourceURL)
            try await requireUnlockedIfPathInsideAppOrContainer(destURL)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        let outcome: LCAgentToolExecutionOutcome = await Task.detached(priority: .userInitiated) {
            do {
                let fm = FileManager.default
                var srcIsDir: ObjCBool = false
                guard fm.fileExists(atPath: sourceURL.path, isDirectory: &srcIsDir) else {
                    return Self.errorOutcome("Source path not found in \(srcScope.label): '\(srcRel)'.")
                }

                let canonicalSrc = sourceURL.resolvingSymlinksInPath().standardizedFileURL.path
                let canonicalDst = destURL.standardizedFileURL.path
                if canonicalSrc == canonicalDst {
                    return Self.errorOutcome("Source and destination refer to the exact same path.")
                }
                if srcIsDir.boolValue {
                    let srcPrefix = canonicalSrc.hasSuffix("/") ? canonicalSrc : canonicalSrc + "/"
                    if canonicalDst.hasPrefix(srcPrefix) {
                        return Self.errorOutcome("Cannot \(verb) a directory into itself or one of its descendants.")
                    }
                }

                try Self.ensureTreeContainsNoCredentialsOrProtectedFiles(at: sourceURL, scope: srcScope.kind, checkProtected: isMove)

                let destExists = fm.fileExists(atPath: destURL.path)
                if destExists {
                    guard overwrite && confirm else {
                        return Self.errorOutcome(
                            "Destination '\(dstRel)' already exists in [\(dstScope.kind.rawValue)] \(dstScope.label). Pass overwrite=true and confirm=true to replace it."
                        )
                    }
                    try Self.validateDestructiveSource(url: destURL, scope: dstScope.kind, relPath: dstRel)
                    try Self.ensureTreeContainsNoCredentialsOrProtectedFiles(at: destURL, scope: dstScope.kind, checkProtected: true)
                }

                let parentDir = destURL.deletingLastPathComponent()
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                let verifiedDestURL = try Self.resolveSafePath(rootURL: dstScope.rootURL, relativePath: dstRel, allowEmpty: false)

                if destExists {
                    try fm.removeItem(at: verifiedDestURL)
                }

                if isMove {
                    do {
                        try fm.moveItem(at: sourceURL, to: verifiedDestURL)
                    } catch {
                        // Cross-volume fallback: copy then remove source.
                        try fm.copyItem(at: sourceURL, to: verifiedDestURL)
                        try fm.removeItem(at: sourceURL)
                    }
                } else {
                    try fm.copyItem(at: sourceURL, to: verifiedDestURL)
                }

                let past = isMove ? "Moved" : "Copied"
                return LCAgentToolExecutionOutcome(
                    content: "\(past) [\(srcScope.kind.rawValue)] '\(srcRel)' -> [\(dstScope.kind.rawValue)] '\(dstRel)'."
                )
            } catch {
                return Self.errorOutcome("\(verb.capitalized) failed: \(error.localizedDescription)")
            }
        }.value

        if !outcome.isError {
            if isMove {
                await notifyPostMutation(scope: srcScope, touchedURLs: [sourceURL])
            }
            await notifyPostMutation(scope: dstScope, touchedURLs: [destURL])
        }
        return outcome
    }

    private static func executeDelete(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("Safety guard: lc_file_manager(action='delete') is destructive and requires confirm=true. Confirm with ask_user first.")
        }
        let relPath = trimmedArg(args, "path")
        guard !relPath.isEmpty else {
            return errorOutcome("Blocked: refusing to delete scope root ''. Provide a specific relative 'path'.")
        }

        let scope: ResolvedScope
        switch await resolveScope(args: args, activeProjectId: activeProjectId, isDestination: false, ensureExists: false) {
        case .success(let resolved): scope = resolved
        case .failure(let err): return err
        }
        defer { scope.stopAccess() }

        let targetURL: URL
        do {
            targetURL = try resolveSafePath(rootURL: scope.rootURL, relativePath: relPath, allowEmpty: false)
            try validateDestructiveSource(url: targetURL, scope: scope.kind, relPath: relPath)
            try await requireUnlockedIfPathInsideAppOrContainer(targetURL)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        let outcome: LCAgentToolExecutionOutcome = await Task.detached(priority: .userInitiated) {
            do {
                let fm = FileManager.default
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: targetURL.path, isDirectory: &isDir) else {
                    return Self.errorOutcome("Path not found in \(scope.label): '\(relPath)'.")
                }
                try Self.ensureTreeContainsNoCredentialsOrProtectedFiles(at: targetURL, scope: scope.kind, checkProtected: true)
                let sizeBytes: Int64 = isDir.boolValue
                    ? Self.calculateDirectorySize(at: targetURL, maxFiles: 25_000)
                    : Int64((try? targetURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                try fm.removeItem(at: targetURL)
                return LCAgentToolExecutionOutcome(
                    content: "Deleted '\(relPath)' from [\(scope.kind.rawValue)] \(scope.label) (freed \(Self.formatBytes(sizeBytes)))."
                )
            } catch {
                return Self.errorOutcome("Delete failed: \(error.localizedDescription)")
            }
        }.value

        if !outcome.isError {
            await notifyPostMutation(scope: scope, touchedURLs: [targetURL])
        }
        return outcome
    }

    private static func executeZip(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) async -> LCAgentToolExecutionOutcome {
        let destRel = trimmedArg(args, "destination_path")
        let overwrite = args["overwrite"]?.boolValue ?? false
        let confirm = args["confirm"]?.boolValue ?? false
        guard !destRel.isEmpty else {
            return errorOutcome("Missing required parameter 'destination_path' for action='zip'.")
        }

        var sourceRels: [String] = []
        if let arr = args["paths"]?.arrayValue {
            for item in arr {
                if let s = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                    sourceRels.append(s)
                }
            }
        }
        let singlePath = trimmedArg(args, "path")
        if !singlePath.isEmpty && !sourceRels.contains(singlePath) {
            sourceRels.append(singlePath)
        }
        guard !sourceRels.isEmpty else {
            return errorOutcome("Provide 'path' or non-empty 'paths' for action='zip'.")
        }
        guard sourceRels.count <= maxZipInputs else {
            return errorOutcome("Too many source paths for action='zip' (max \(maxZipInputs)).")
        }

        let srcScope: ResolvedScope
        switch await resolveScope(args: args, activeProjectId: activeProjectId, isDestination: false, ensureExists: false) {
        case .success(let resolved): srcScope = resolved
        case .failure(let err): return err
        }
        defer { srcScope.stopAccess() }

        let dstScope: ResolvedScope
        switch await resolveScope(args: args, activeProjectId: activeProjectId, isDestination: true, ensureExists: true) {
        case .success(let resolved): dstScope = resolved
        case .failure(let err): return err
        }
        defer { dstScope.stopAccess() }

        var resolvedSources: [(rel: String, url: URL)] = []
        let destURL: URL
        do {
            for rel in sourceRels {
                let url = try resolveSafePath(rootURL: srcScope.rootURL, relativePath: rel, allowEmpty: false)
                try validateReadableTarget(url: url, relPath: rel)
                try await requireUnlockedIfPathInsideAppOrContainer(url)
                resolvedSources.append((rel, url))
            }
            destURL = try resolveSafePath(rootURL: dstScope.rootURL, relativePath: destRel, allowEmpty: false)
            try validateMutableTarget(url: destURL, scope: dstScope.kind, relPath: destRel, allowSystemRootChildCreation: false)
            try await requireUnlockedIfPathInsideAppOrContainer(destURL)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        let capturedSources = resolvedSources
        let outcome: LCAgentToolExecutionOutcome = await Task.detached(priority: .userInitiated) {
            do {
                let fm = FileManager.default
                var mappings: [[String: Any]] = []
                mappings.reserveCapacity(capturedSources.count)
                var usedPrefixes: Set<String> = []

                for entry in capturedSources {
                    guard fm.fileExists(atPath: entry.url.path) else {
                        return Self.errorOutcome("Zip source not found in \(srcScope.label): '\(entry.rel)'.")
                    }
                    try Self.ensureTreeContainsNoCredentialsOrProtectedFiles(at: entry.url, scope: srcScope.kind, checkProtected: false)

                    var archivePrefix = entry.url.lastPathComponent
                    if !usedPrefixes.insert(archivePrefix.lowercased()).inserted {
                        archivePrefix = entry.rel
                    }
                    mappings.append([
                        "sourcePath": entry.url.path,
                        "archivePrefix": archivePrefix,
                        "skipSymlinks": true,
                        "excludedNames": [".DS_Store", "pass.txt"]
                    ])
                }

                let destExists = fm.fileExists(atPath: destURL.path)
                if destExists {
                    guard overwrite && confirm else {
                        return Self.errorOutcome(
                            "Destination archive '\(destRel)' already exists in [\(dstScope.kind.rawValue)] \(dstScope.label). Pass overwrite=true and confirm=true to replace it."
                        )
                    }
                    try Self.validateDestructiveSource(url: destURL, scope: dstScope.kind, relPath: destRel)
                }

                let parentDir = destURL.deletingLastPathComponent()
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                let verifiedDestURL = try Self.resolveSafePath(rootURL: dstScope.rootURL, relativePath: destRel, allowEmpty: false)

                let stagingZip = fm.temporaryDirectory.appendingPathComponent("lc_fm_zip_\(UUID().uuidString).zip")
                defer { try? fm.removeItem(at: stagingZip) }

                if let archiveErr = LCCreateZipArchive(stagingZip.path, mappings) {
                    return Self.errorOutcome("ZIP creation failed: \(archiveErr)")
                }
                guard fm.fileExists(atPath: stagingZip.path) else {
                    return Self.errorOutcome("ZIP archive was not produced.")
                }

                if destExists {
                    try fm.removeItem(at: verifiedDestURL)
                }
                do {
                    try fm.moveItem(at: stagingZip, to: verifiedDestURL)
                } catch {
                    try fm.copyItem(at: stagingZip, to: verifiedDestURL)
                }

                let zipSize = Int64((try? verifiedDestURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                return LCAgentToolExecutionOutcome(
                    content: "Created ZIP archive [\(dstScope.kind.rawValue)] '\(destRel)' from \(capturedSources.count) source item(s) (\(Self.formatBytes(zipSize)))."
                )
            } catch {
                return Self.errorOutcome("ZIP failed: \(error.localizedDescription)")
            }
        }.value

        if !outcome.isError {
            await notifyPostMutation(scope: dstScope, touchedURLs: [destURL])
        }
        return outcome
    }

    private static func executeUnzip(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) async -> LCAgentToolExecutionOutcome {
        let srcRel = trimmedArg(args, "path")
        let dstRel = trimmedArg(args, "destination_path")
        let overwrite = args["overwrite"]?.boolValue ?? false
        let confirm = args["confirm"]?.boolValue ?? false

        guard !srcRel.isEmpty else {
            return errorOutcome("Missing required parameter 'path' (archive path) for action='unzip'.")
        }
        guard !dstRel.isEmpty else {
            return errorOutcome("Missing required parameter 'destination_path' (extraction directory) for action='unzip'.")
        }

        let srcScope: ResolvedScope
        switch await resolveScope(args: args, activeProjectId: activeProjectId, isDestination: false, ensureExists: false) {
        case .success(let resolved): srcScope = resolved
        case .failure(let err): return err
        }
        defer { srcScope.stopAccess() }

        let dstScope: ResolvedScope
        switch await resolveScope(args: args, activeProjectId: activeProjectId, isDestination: true, ensureExists: true) {
        case .success(let resolved): dstScope = resolved
        case .failure(let err): return err
        }
        defer { dstScope.stopAccess() }

        let sourceURL: URL
        let destURL: URL
        do {
            sourceURL = try resolveSafePath(rootURL: srcScope.rootURL, relativePath: srcRel, allowEmpty: false)
            destURL = try resolveSafePath(rootURL: dstScope.rootURL, relativePath: dstRel, allowEmpty: false)
            try validateReadableTarget(url: sourceURL, relPath: srcRel)
            try validateMutableTarget(url: destURL, scope: dstScope.kind, relPath: dstRel, allowSystemRootChildCreation: true)
            try await requireUnlockedIfPathInsideAppOrContainer(sourceURL)
            try await requireUnlockedIfPathInsideAppOrContainer(destURL)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        let outcome: LCAgentToolExecutionOutcome = await Task.detached(priority: .userInitiated) {
            do {
                let fm = FileManager.default
                var srcIsDir: ObjCBool = false
                guard fm.fileExists(atPath: sourceURL.path, isDirectory: &srcIsDir), !srcIsDir.boolValue else {
                    return Self.errorOutcome("Archive file not found in \(srcScope.label): '\(srcRel)'.")
                }

                var dstIsDir: ObjCBool = false
                let dstExists = fm.fileExists(atPath: destURL.path, isDirectory: &dstIsDir)
                if dstExists {
                    if !dstIsDir.boolValue {
                        return Self.errorOutcome("Destination '\(dstRel)' exists and is a file, not a directory.")
                    }
                    let existingChildren = (try? fm.contentsOfDirectory(atPath: destURL.path)) ?? []
                    if !existingChildren.isEmpty && !(overwrite && confirm) {
                        return Self.errorOutcome(
                            "Destination directory '\(dstRel)' already exists and is non-empty. Pass overwrite=true and confirm=true to extract into/replace matching entries."
                        )
                    }
                }

                // Extract into isolated staging directory first so unsafe archives cannot pollute destination.
                let stagingDir = fm.temporaryDirectory.appendingPathComponent("lc_fm_unzip_\(UUID().uuidString)", isDirectory: true)
                try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                defer { try? fm.removeItem(at: stagingDir) }

                if let extractErr = LCExtractArchiveAtPath(sourceURL.path, stagingDir.path, Self.safeExtractOptions, nil) {
                    return Self.errorOutcome("Archive extraction failed: \(extractErr)")
                }

                // Audit extracted tree before moving anything into the destination scope.
                let destInStudio = dstScope.kind == .studio
                    || Self.canonicalPath(destURL).hasPrefix(Self.canonicalDirPrefix(LCPath.studioProjectsPath))
                let (fileCount, totalBytes) = try Self.auditExtractedStagingTree(
                    stagingDir: stagingDir,
                    destScope: dstScope.kind,
                    destInStudio: destInStudio
                )

                try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
                let verifiedDestURL = try Self.resolveSafePath(rootURL: dstScope.rootURL, relativePath: dstRel, allowEmpty: false)

                let topLevel = try fm.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil)
                for item in topLevel {
                    let targetItem = verifiedDestURL.appendingPathComponent(item.lastPathComponent)
                    if fm.fileExists(atPath: targetItem.path) {
                        try Self.validateDestructiveSource(url: targetItem, scope: dstScope.kind, relPath: "\(dstRel)/\(item.lastPathComponent)")
                        try Self.ensureTreeContainsNoCredentialsOrProtectedFiles(at: targetItem, scope: dstScope.kind, checkProtected: true)
                        try fm.removeItem(at: targetItem)
                    }
                    do {
                        try fm.moveItem(at: item, to: targetItem)
                    } catch {
                        try fm.copyItem(at: item, to: targetItem)
                    }
                }

                return LCAgentToolExecutionOutcome(
                    content: "Extracted [\(srcScope.kind.rawValue)] '\(srcRel)' -> [\(dstScope.kind.rawValue)] '\(dstRel)' (\(fileCount) file(s), \(Self.formatBytes(totalBytes)))."
                )
            } catch {
                return Self.errorOutcome("Unzip failed: \(error.localizedDescription)")
            }
        }.value

        if !outcome.isError {
            await notifyPostMutation(scope: dstScope, touchedURLs: [destURL])
        }
        return outcome
    }

    // MARK: - Scope Resolution

    @MainActor
    private static func resolveScope(
        args: [String: LCJSONValue],
        activeProjectId: String?,
        isDestination: Bool,
        ensureExists: Bool
    ) async -> Resolution<ResolvedScope> {
        let rawScope: String
        if isDestination {
            let explicitDst = trimmedArg(args, "destination_scope").lowercased()
            let fallbackSrc = trimmedArg(args, "scope").lowercased()
            rawScope = explicitDst.isEmpty ? (fallbackSrc.isEmpty ? "documents" : fallbackSrc) : explicitDst
        } else {
            let explicit = trimmedArg(args, "scope").lowercased()
            rawScope = explicit.isEmpty ? "documents" : explicit
        }

        guard let kind = ScopeKind(rawValue: rawScope) else {
            return .failure(errorOutcome("Invalid scope '\(rawScope)'. Allowed scopes: documents, app_group, app_data, studio, modules, tmp."))
        }

        let fm = FileManager.default
        switch kind {
        case .documents:
            let root = LCPath.docPath
            if ensureExists { try? fm.createDirectory(at: root, withIntermediateDirectories: true) }
            return .success(ResolvedScope(kind: .documents, rootURL: root, label: "LiveContainer Documents", studioProjectId: nil, stopAccess: {}))

        case .appGroup:
            let root = LCPath.lcGroupDocPath
            if ensureExists { try? fm.createDirectory(at: root, withIntermediateDirectories: true) }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
                return .failure(errorOutcome("LiveContainer App Group directory does not exist on disk."))
            }
            return .success(ResolvedScope(kind: .appGroup, rootURL: root, label: "LiveContainer App Group", studioProjectId: nil, stopAccess: {}))

        case .modules:
            let root = LCPath.modulePath
            if ensureExists { try? fm.createDirectory(at: root, withIntermediateDirectories: true) }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
                return .failure(errorOutcome("LiveContainer Modules directory does not exist on disk."))
            }
            return .success(ResolvedScope(kind: .modules, rootURL: root, label: "LiveContainer Modules", studioProjectId: nil, stopAccess: {}))

        case .tmp:
            let root = fm.temporaryDirectory
            if ensureExists { try? fm.createDirectory(at: root, withIntermediateDirectories: true) }
            return .success(ResolvedScope(kind: .tmp, rootURL: root, label: "LiveContainer Temporary Directory", studioProjectId: nil, stopAccess: {}))

        case .studio:
            let requestedId: String
            if isDestination {
                let dstId = trimmedArg(args, "destination_project_id")
                requestedId = dstId.isEmpty ? trimmedArg(args, "project_id") : dstId
            } else {
                requestedId = trimmedArg(args, "project_id")
            }
            let resolvedId = requestedId.isEmpty ? (activeProjectId ?? "") : requestedId
            guard !resolvedId.isEmpty else {
                return .failure(errorOutcome("No Studio project_id provided and no active Studio project is selected."))
            }
            guard let project = LCStudioProjectStore.loadProject(id: resolvedId) else {
                return .failure(errorOutcome("Studio project '\(resolvedId)' was not found."))
            }
            let dir = LCStudioProjectStore.projectDirectory(id: project.id)
            return .success(ResolvedScope(
                kind: .studio,
                rootURL: dir,
                label: "Studio project '\(project.name)' [\(project.id)]",
                studioProjectId: project.id,
                stopAccess: {}
            ))

        case .appData:
            let bundleId: String
            let name: String
            let containerQuery: String
            if isDestination {
                let dstBundle = trimmedArg(args, "destination_bundle_id")
                let dstName = trimmedArg(args, "destination_name")
                let dstContainer = trimmedArg(args, "destination_container_folder_name")
                bundleId = dstBundle.isEmpty ? trimmedArg(args, "bundle_id") : dstBundle
                name = dstName.isEmpty ? trimmedArg(args, "name") : dstName
                containerQuery = dstContainer.isEmpty ? trimmedArg(args, "container_folder_name") : dstContainer
            } else {
                bundleId = trimmedArg(args, "bundle_id")
                name = trimmedArg(args, "name")
                containerQuery = trimmedArg(args, "container_folder_name")
            }

            guard !bundleId.isEmpty || !name.isEmpty else {
                return .failure(errorOutcome("Provide 'bundle_id' or 'name' when using scope='app_data'."))
            }

            let model = DataManager.shared.model
            guard let app = findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                let sample = model.apps.prefix(10).map { "\($0.displayName) (\($0.bundleIdentifier))" }.joined(separator: ", ")
                return .failure(errorOutcome("Installed app not found for bundle_id='\(bundleId)' name='\(name)'. Available: \(sample)"))
            }

            do {
                try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
            } catch {
                return .failure(errorOutcome(error.localizedDescription))
            }

            let displayName = app.appInfo.displayName() ?? app.displayName
            let selectedContainer: LCContainer?
            if !containerQuery.isEmpty {
                let matched = app.uiContainers.first(where: { $0.folderName.caseInsensitiveCompare(containerQuery) == .orderedSame })
                    ?? app.uiContainers.first(where: { $0.name.caseInsensitiveCompare(containerQuery) == .orderedSame })
                guard let matched else {
                    let available = app.uiContainers.map { "\($0.name)[\($0.folderName)]" }.joined(separator: ", ")
                    return .failure(errorOutcome("Data container '\(containerQuery)' not found for '\(displayName)'. Available: \(available.isEmpty ? "(none)" : available)"))
                }
                selectedContainer = matched
            } else {
                selectedContainer = app.uiSelectedContainer ?? app.uiContainers.first
            }

            if let container = selectedContainer {
                do {
                    let accessed = try LCAgentLiveContainerTools.resolveAccessibleContainerURL(container)
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: accessed.url.path, isDirectory: &isDir), isDir.boolValue else {
                        accessed.stopAccess()
                        return .failure(errorOutcome("Data container '\(container.name)' [\(container.folderName)] for '\(displayName)' does not exist on disk yet."))
                    }
                    return .success(ResolvedScope(
                        kind: .appData,
                        rootURL: accessed.url,
                        label: "app_data '\(displayName)' [\(container.folderName)]",
                        studioProjectId: nil,
                        stopAccess: accessed.stopAccess
                    ))
                } catch {
                    return .failure(errorOutcome("Failed to access data container '\(container.name)': \(error.localizedDescription)"))
                }
            }

            if let folderName = (app.uiDefaultDataFolder ?? app.appInfo.dataUUID)?.trimmingCharacters(in: .whitespacesAndNewlines),
               isSafeSingleComponent(folderName) {
                let primaryBase = app.uiIsShared ? LCPath.lcGroupDataPath : LCPath.dataPath
                let fallbackBase = app.uiIsShared ? LCPath.dataPath : LCPath.lcGroupDataPath
                for base in [primaryBase, fallbackBase] {
                    let candidate = base.appendingPathComponent(folderName, isDirectory: true)
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                        return .success(ResolvedScope(
                            kind: .appData,
                            rootURL: candidate,
                            label: "app_data '\(displayName)' [\(folderName)]",
                            studioProjectId: nil,
                            stopAccess: {}
                        ))
                    }
                }
            }

            return .failure(errorOutcome("Installed app '\(displayName)' (\(app.bundleIdentifier)) has no active data container on disk yet."))
        }
    }

    // MARK: - Canonical Containment & Security Guardrails

    private enum GuardError: LocalizedError {
        case blocked(String)
        var errorDescription: String? {
            switch self {
            case .blocked(let msg): return msg
            }
        }
    }

    /// Component-by-component canonical containment & symlink escape rejection.
    private static func resolveSafePath(
        rootURL: URL,
        relativePath: String,
        allowEmpty: Bool
    ) throws -> URL {
        let fm = FileManager.default
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw GuardError.blocked("Scope root directory does not exist on disk.")
        }

        let canonicalRootURL = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let canonicalRootPath = canonicalRootURL.path
        let rootPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"

        var trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "." || trimmed == "/" {
            trimmed = ""
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }

        if trimmed.isEmpty {
            if allowEmpty {
                return canonicalRootURL
            }
            throw GuardError.blocked("Relative path must not be empty.")
        }

        guard !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw GuardError.blocked("Blocked unsafe path: '\(relativePath)'.")
        }

        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else {
            throw GuardError.blocked("Blocked unsafe path: '\(relativePath)'.")
        }
        for comp in components {
            if comp.isEmpty || comp == "." || comp == ".." {
                throw GuardError.blocked("Blocked path traversal component in '\(relativePath)'.")
            }
        }

        var cursorURL = canonicalRootURL
        for comp in components {
            cursorURL.appendPathComponent(comp)
            // Check symlink key unconditionally so broken/dangling symlinks are also rejected.
            if let vals = try? cursorURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
               vals.isSymbolicLink == true {
                throw GuardError.blocked("Blocked symlink traversal at '\(comp)' in '\(relativePath)'.")
            }
            if fm.fileExists(atPath: cursorURL.path) {
                let resolvedStep = cursorURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolvedStep.hasPrefix(rootPrefix) else {
                    throw GuardError.blocked("Blocked symlink escape outside scope root for '\(relativePath)'.")
                }
            }
        }

        let finalURL = cursorURL.standardizedFileURL
        guard finalURL.path.hasPrefix(rootPrefix) else {
            throw GuardError.blocked("Blocked out-of-sandbox path: '\(relativePath)'.")
        }
        if fm.fileExists(atPath: finalURL.path) {
            let resolvedFinal = finalURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedFinal.hasPrefix(rootPrefix) else {
                throw GuardError.blocked("Blocked symlink escape outside scope root for '\(relativePath)'.")
            }
        }
        return finalURL
    }

    private static func isBlockedCredentialFileName(_ name: String) -> Bool {
        let lower = name.lowercased()
        let ext = (lower as NSString).pathExtension
        if ext == "p12" || ext == "pfx" {
            return true
        }
        return lower == "pass.txt"
            || lower.hasPrefix("certpassword")
            || lower.hasPrefix("cert_password")
            || lower.hasPrefix("certificatepassword")
    }

    private static func validateReadableTarget(url: URL, relPath: String) throws {
        if isBlockedCredentialFileName(url.lastPathComponent) {
            throw GuardError.blocked("Blocked: signing credential file '\(relPath)' cannot be accessed.")
        }
        let comps = relPath.split(separator: "/").map(String.init)
        if comps.contains(where: { isBlockedCredentialFileName($0) }) {
            throw GuardError.blocked("Blocked: signing credential path '\(relPath)' cannot be accessed.")
        }
    }

    private static func validateMutableTarget(
        url: URL,
        scope: ScopeKind,
        relPath: String,
        allowSystemRootChildCreation: Bool
    ) throws {
        try validateReadableTarget(url: url, relPath: relPath)

        if isInsideApplicationsBundleRoot(url: url, scope: scope, relPath: relPath) {
            throw GuardError.blocked("Blocked: mutations inside installed app bundles (Applications/) are prohibited. Use binary_patch_macho or ipa_repack_and_sign instead.")
        }
        if isProtectedFile(url: url, scope: scope, relPath: relPath) {
            throw GuardError.blocked("Blocked: refusing to modify protected LiveContainer/Studio metadata file '\(relPath)'.")
        }
        if !allowSystemRootChildCreation && isProtectedSystemRoot(url: url, scope: scope, relPath: relPath) {
            throw GuardError.blocked("Blocked: refusing to overwrite LiveContainer system root '\(relPath)'.")
        }
    }

    private static func validateDestructiveSource(
        url: URL,
        scope: ScopeKind,
        relPath: String
    ) throws {
        try validateReadableTarget(url: url, relPath: relPath)

        if relPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw GuardError.blocked("Blocked: refusing to delete, move, or rename scope root ''.")
        }
        if isProtectedSystemRoot(url: url, scope: scope, relPath: relPath) {
            throw GuardError.blocked("Blocked: refusing to delete, move, or rename LiveContainer system root '\(relPath)'.")
        }
        if isInsideApplicationsBundleRoot(url: url, scope: scope, relPath: relPath) {
            throw GuardError.blocked("Blocked: mutations inside installed app bundles (Applications/) are prohibited.")
        }
        if isProtectedFile(url: url, scope: scope, relPath: relPath) {
            throw GuardError.blocked("Blocked: refusing to delete, move, or rename protected file '\(relPath)'.")
        }
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func canonicalDirPrefix(_ url: URL) -> String {
        let p = canonicalPath(url)
        return p.hasSuffix("/") ? p : p + "/"
    }

    private static func isInsideApplicationsBundleRoot(url: URL, scope: ScopeKind, relPath: String) -> Bool {
        if scope == .documents || scope == .appGroup {
            let normalized = relPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            if normalized == "applications" || normalized.hasPrefix("applications/") {
                return true
            }
        }
        let target = canonicalPath(url)
        for root in [LCPath.bundlePath, LCPath.lcGroupBundlePath] {
            let rootPath = canonicalPath(root)
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            if target == rootPath || target.hasPrefix(prefix) {
                return true
            }
        }
        return false
    }

    private static func isProtectedSystemRoot(url: URL, scope: ScopeKind, relPath: String) -> Bool {
        let normalizedRel = relPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        if normalizedRel.isEmpty {
            return true
        }
        if (scope == .documents || scope == .appGroup) && protectedRelativeRoots.contains(normalizedRel) {
            return true
        }

        let target = canonicalPath(url)
        let systemURLs: [URL] = [
            LCPath.docPath,
            LCPath.lcGroupDocPath,
            LCPath.bundlePath,
            LCPath.lcGroupBundlePath,
            LCPath.docPath.appendingPathComponent("Data"),
            LCPath.lcGroupDocPath.appendingPathComponent("Data"),
            LCPath.dataPath,
            LCPath.lcGroupDataPath,
            LCPath.appGroupPath,
            LCPath.lcGroupAppGroupPath,
            LCPath.modulePath,
            LCPath.lcGroupModulePath,
            LCPath.studioProjectsPath,
            LCPath.studioSDKsPath,
            LCPath.agentDataPath,
            LCPath.dumpsPath,
            LCPath.lcGroupDumpsPath,
            FileManager.default.temporaryDirectory
        ]
        for sysURL in systemURLs {
            if target == canonicalPath(sysURL) {
                return true
            }
        }
        return false
    }

    private static func isProtectedFile(url: URL, scope: ScopeKind, relPath: String) -> Bool {
        let name = url.lastPathComponent.lowercased()
        if protectedFileNames.contains(name) {
            return true
        }
        if name == "project.json" {
            if scope == .studio {
                return true
            }
            let studioPrefix = canonicalDirPrefix(LCPath.studioProjectsPath)
            if canonicalPath(url).hasPrefix(studioPrefix) {
                return true
            }
        }
        let relLower = relPath.lowercased()
        if relLower.hasSuffix("/project.json") && (scope == .studio || relLower.hasPrefix("studioprojects/")) {
            return true
        }
        return false
    }

    /// Walks a directory or file to verify no signing credential files (and optionally no protected files or symlinks)
    /// are present inside an operation target tree.
    private static func ensureTreeContainsNoCredentialsOrProtectedFiles(
        at rootURL: URL,
        scope: ScopeKind,
        checkProtected: Bool
    ) throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir) else { return }

        let name = rootURL.lastPathComponent
        if isBlockedCredentialFileName(name) {
            throw GuardError.blocked("Blocked: signing credential file '\(name)' cannot be processed.")
        }
        if checkProtected && isProtectedFile(url: rootURL, scope: scope, relPath: name) {
            throw GuardError.blocked("Blocked: protected metadata file '\(name)' cannot be moved or deleted.")
        }

        guard isDir.boolValue else { return }
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey],
            options: []
        ) else { return }

        var visited = 0
        for case let item as URL in enumerator {
            visited += 1
            if visited > 25_000 { break }
            let itemName = item.lastPathComponent
            if isBlockedCredentialFileName(itemName) {
                throw GuardError.blocked("Blocked: directory contains signing credential file '\(itemName)'.")
            }
            if checkProtected && isProtectedFile(url: item, scope: scope, relPath: itemName) {
                throw GuardError.blocked("Blocked: directory contains protected file '\(itemName)'.")
            }
            if let vals = try? item.resourceValues(forKeys: [.isSymbolicLinkKey]), vals.isSymbolicLink == true {
                if checkProtected {
                    // Reject deleting/moving through escaping symlinks
                    let rootPrefix = canonicalDirPrefix(rootURL)
                    if !canonicalPath(item).hasPrefix(rootPrefix) {
                        throw GuardError.blocked("Blocked: directory contains symlink escaping outside target ('\(itemName)').")
                    }
                }
            }
        }
    }

    private static func auditExtractedStagingTree(
        stagingDir: URL,
        destScope: ScopeKind,
        destInStudio: Bool
    ) throws -> (fileCount: Int, totalBytes: Int64) {
        let fm = FileManager.default
        let stagingPrefix = canonicalDirPrefix(stagingDir)
        guard let enumerator = fm.enumerator(
            at: stagingDir,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey],
            options: []
        ) else {
            return (0, 0)
        }

        var fileCount = 0
        var totalBytes: Int64 = 0
        for case let item as URL in enumerator {
            let name = item.lastPathComponent
            let vals = try? item.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            if vals?.isSymbolicLink == true {
                throw GuardError.blocked("Blocked: archive contained symlink entry '\(name)'.")
            }
            if !canonicalPath(item).hasPrefix(stagingPrefix) {
                throw GuardError.blocked("Blocked: archive entry '\(name)' escaped extraction staging root.")
            }
            if isBlockedCredentialFileName(name) {
                throw GuardError.blocked("Blocked: archive contains prohibited signing credential file '\(name)'.")
            }
            if isProtectedFile(url: item, scope: destScope, relPath: name)
                || (destInStudio && name.lowercased() == "project.json") {
                throw GuardError.blocked("Blocked: archive attempts to write protected metadata file '\(name)'.")
            }
            if vals?.isRegularFile == true {
                fileCount += 1
                totalBytes += Int64(vals?.fileSize ?? 0)
            }
        }
        return (fileCount, totalBytes)
    }

    // MARK: - Locked / Hidden App & Container-UUID Guards

    @MainActor
    private static func requireUnlockedIfPathInsideAppOrContainer(_ url: URL) async throws {
        // 1. Installed .app bundles guard
        try await LCAgentBinaryPatchTools.requireUnlockedIfPathInsideInstalledApp(url)

        // 2. Installed app data container UUID guard
        let model = DataManager.shared.model
        guard !model.isHiddenAppUnlocked else { return }

        let targetCanonical = canonicalPath(url)
        let dataRoots = [LCPath.dataPath, LCPath.lcGroupDataPath].map { canonicalDirPrefix($0) }
        var containerFolderFromPath: String? = nil
        for prefix in dataRoots where targetCanonical.hasPrefix(prefix) {
            let remainder = String(targetCanonical.dropFirst(prefix.count))
            if let first = remainder.split(separator: "/").first, !first.isEmpty {
                containerFolderFromPath = String(first)
                break
            }
        }

        for app in allUniqueApps(in: model) where (app.uiIsLocked || app.uiIsHidden) {
            if let folder = containerFolderFromPath {
                let matchesUUID = app.uiContainers.contains {
                    $0.folderName.caseInsensitiveCompare(folder) == .orderedSame
                }
                || (app.uiDefaultDataFolder?.caseInsensitiveCompare(folder) == .orderedSame)
                || (app.appInfo.dataUUID?.caseInsensitiveCompare(folder) == .orderedSame)
                if matchesUUID {
                    try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
                    return
                }
            }
            for container in app.uiContainers {
                let cURL = container.resolvedContainerURL ?? container.containerURL
                let cPath = canonicalPath(cURL)
                let cPrefix = cPath.hasSuffix("/") ? cPath : cPath + "/"
                if targetCanonical == cPath || targetCanonical.hasPrefix(cPrefix) {
                    try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
                    return
                }
            }
        }
    }

    @MainActor
    private static func collectLockedCanonicalPrefixes() -> [String] {
        let model = DataManager.shared.model
        guard !model.isHiddenAppUnlocked else { return [] }

        var prefixes: [String] = []
        for app in allUniqueApps(in: model) where (app.uiIsLocked || app.uiIsHidden) {
            if let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty {
                prefixes.append(canonicalPath(URL(fileURLWithPath: bundlePath, isDirectory: true)))
            }
            for container in app.uiContainers {
                let cURL = container.resolvedContainerURL ?? container.containerURL
                prefixes.append(canonicalPath(cURL))
                prefixes.append(canonicalPath(LCPath.dataPath.appendingPathComponent(container.folderName, isDirectory: true)))
                prefixes.append(canonicalPath(LCPath.lcGroupDataPath.appendingPathComponent(container.folderName, isDirectory: true)))
            }
            if let defaultFolder = app.uiDefaultDataFolder ?? app.appInfo.dataUUID, isSafeSingleComponent(defaultFolder) {
                prefixes.append(canonicalPath(LCPath.dataPath.appendingPathComponent(defaultFolder, isDirectory: true)))
                prefixes.append(canonicalPath(LCPath.lcGroupDataPath.appendingPathComponent(defaultFolder, isDirectory: true)))
            }
        }
        return prefixes
    }

    private static func isPathInsideLockedPrefixes(_ canonicalTarget: String, prefixes: [String]) -> Bool {
        for base in prefixes {
            let withSlash = base.hasSuffix("/") ? base : base + "/"
            if canonicalTarget == base || canonicalTarget.hasPrefix(withSlash) {
                return true
            }
        }
        return false
    }

    // MARK: - Post-Mutation Store Refresh

    @MainActor
    private static func notifyPostMutation(scope: ResolvedScope, touchedURLs: [URL]) {
        let modulePrefixes = [LCPath.modulePath, LCPath.lcGroupModulePath].map { canonicalDirPrefix($0) }
        let touchedModules = scope.kind == .modules || touchedURLs.contains { url in
            let p = canonicalPath(url)
            return modulePrefixes.contains(where: { p.hasPrefix($0) || p == String($0.dropLast()) })
        }
        if touchedModules {
            refreshModuleFoldersAndNotify()
        }

        if let studioProjectId = scope.studioProjectId {
            LCStudioProjectStore.touchProjectUpdatedAt(id: studioProjectId)
        } else {
            let studioPrefix = canonicalDirPrefix(LCPath.studioProjectsPath)
            for url in touchedURLs {
                let p = canonicalPath(url)
                if p.hasPrefix(studioPrefix) {
                    let remainder = String(p.dropFirst(studioPrefix.count))
                    if let projectId = remainder.split(separator: "/").first, !projectId.isEmpty {
                        LCStudioProjectStore.touchProjectUpdatedAt(id: String(projectId))
                    }
                }
            }
        }
    }

    @MainActor
    private static func refreshModuleFoldersAndNotify() {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: LCPath.modulePath.path)) ?? []
        var folders: [String] = []
        for rawName in names {
            let lowerRaw = rawName.lowercased()
            guard lowerRaw != "moduleinfo.plist", lowerRaw != "tweakinfo.plist", rawName != ".DS_Store" else { continue }
            let url = LCPath.modulePath.appendingPathComponent(rawName)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let displayName = rawName.hasSuffix(disabledSuffix)
                ? String(rawName.dropLast(disabledSuffix.count))
                : rawName
            let lowerDisplay = displayName.lowercased()
            guard !lowerDisplay.hasSuffix(".framework"),
                  lowerDisplay != "moduleloader.dylib",
                  lowerDisplay != "tweakloader.dylib" else {
                continue
            }
            folders.append(displayName)
        }
        folders.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let model = DataManager.shared.model
        if model.moduleFolderNames != folders {
            model.moduleFolderNames = folders
        }
        NotificationCenter.default.post(name: LCModuleInstallService.modulesNotificationName, object: nil)
    }

    // MARK: - Installed App Lookup & Formatting Helpers

    @MainActor
    private static func allUniqueApps(in model: SharedModel) -> [LCAppModel] {
        var seen = Set<ObjectIdentifier>()
        var result: [LCAppModel] = []
        for app in model.apps where seen.insert(ObjectIdentifier(app)).inserted {
            result.append(app)
        }
        for app in model.arm32EmuApps where seen.insert(ObjectIdentifier(app)).inserted {
            result.append(app)
        }
        for app in model.hiddenApps where seen.insert(ObjectIdentifier(app)).inserted {
            result.append(app)
        }
        return result
    }

    @MainActor
    private static func findInstalledApp(in model: SharedModel, bundleId: String, name: String) -> LCAppModel? {
        let candidates = allUniqueApps(in: model)
        if !bundleId.isEmpty {
            if let exact = candidates.first(where: { $0.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame }) {
                return exact
            }
            if let byFolder = candidates.first(where: {
                ($0.appInfo.relativeBundlePath ?? "").caseInsensitiveCompare(bundleId) == .orderedSame
            }) {
                return byFolder
            }
        }
        if !name.isEmpty {
            if let exact = candidates.first(where: { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }) {
                return exact
            }
            if let partial = candidates.first(where: { $0.displayName.localizedCaseInsensitiveContains(name) }) {
                return partial
            }
        }
        return nil
    }

    private static func streamingSHA256Hex(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 65_536) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func sniffMagicHeader(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 16), header.count >= 4 else { return nil }
        let bytes = Array(header)
        if bytes.starts(with: [0x50, 0x4B, 0x03, 0x04]) { return "ZIP/IPA archive" }
        if bytes.starts(with: [0x62, 0x70, 0x6C, 0x69, 0x73, 0x74]) { return "Binary Property List (bplist)" }
        if bytes.starts(with: [0xCF, 0xFA, 0xED, 0xFE]) || bytes.starts(with: [0xCE, 0xFA, 0xED, 0xFE]) { return "Mach-O binary" }
        if bytes.starts(with: [0xCA, 0xFE, 0xBA, 0xBE]) || bytes.starts(with: [0xBE, 0xBA, 0xFE, 0xCA]) { return "FAT Mach-O binary" }
        if bytes.starts(with: [0x53, 0x51, 0x4C, 0x69, 0x74, 0x65]) { return "SQLite 3 database" }
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "PNG image" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "JPEG image" }
        if bytes.starts(with: [0x25, 0x50, 0x44, 0x46]) { return "PDF document" }
        if let str = String(data: header, encoding: .utf8), str.hasPrefix("<?xml") || str.hasPrefix("<plist") {
            return "XML / XML Property List"
        }
        return nil
    }

    private static func calculateDirectorySize(at url: URL, maxFiles: Int) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }
        var total: Int64 = 0
        var count = 0
        for case let item as URL in enumerator {
            count += 1
            if count > maxFiles { break }
            let vals = try? item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            if vals?.isSymbolicLink != true, vals?.isRegularFile == true {
                total += Int64(vals?.fileSize ?? 0)
            }
        }
        return total
    }

    private static func isSafeSingleComponent(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
            && trimmed == value
            && trimmed != "."
            && trimmed != ".."
            && !trimmed.contains("/")
            && !trimmed.contains("\\")
            && !trimmed.contains("\0")
    }

    private static func trimmedArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        (args[key]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func errorOutcome(_ message: String) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(content: message, isError: true)
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024.0
        if mb < 1024.0 { return String(format: "%.2f MB", mb) }
        return String(format: "%.2f GB", mb / 1024.0)
    }

    // MARK: - Schema Helpers

    private static func schema(properties: [String: LCJSONValue], required: [String]) -> [String: LCJSONValue] {
        [
            "type": .string("object"),
            "properties": .object(properties),
            "required": .array(required.map(LCJSONValue.string))
        ]
    }

    private static func prop(_ type: String, _ description: String) -> LCJSONValue {
        .object([
            "type": .string(type),
            "description": .string(description)
        ])
    }

    private static func enumProp(_ values: [String], _ description: String) -> LCJSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(values.map(LCJSONValue.string)),
            "description": .string(description)
        ])
    }
}
