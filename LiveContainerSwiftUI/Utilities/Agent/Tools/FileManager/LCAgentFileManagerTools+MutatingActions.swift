//
//  LCAgentFileManagerTools+MutatingActions.swift
//  LiveContainerSwiftUI
//
//  Mutating file, folder, and archive actions (`mkdir`, `write`, `edit`,
//  `rename`, `move`, `copy`, `delete`, `zip`, `unzip`).
//

import CryptoKit
import Foundation

extension LCAgentFileManagerTools {
    // MARK: - Mutating Actions

    static func executeMkdir(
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

    static func executeWrite(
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

    static func executeEdit(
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

    static func executeRename(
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

    static func executeMoveOrCopy(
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

    static func executeDelete(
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

    static func executeZip(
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

    static func executeUnzip(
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
}
