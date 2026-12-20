//
//  LCAgentToolRegistry+WorkspaceHandlers.swift
//  LiveContainerSwiftUI
//
//  Studio project workspace read/write/edit/delete/search handlers.
//

import Foundation

extension LCAgentToolRegistry {
    // MARK: - Workspace / Project Tool Implementations

    enum ProjectIdResolution {
        case resolved(String)
        case failure(LCAgentToolExecutionOutcome)
    }

    static func resolveProjectId(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> ProjectIdResolution {
        if let explicit = args["project_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return .resolved(explicit)
        }
        if let active = activeProjectId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !active.isEmpty {
            return .resolved(active)
        }
        return .failure(LCAgentToolExecutionOutcome(
            content: "No active Studio project is selected. Call list_projects or create_project first, or pass project_id explicitly.",
            isError: true
        ))
    }

    static func executeListProjects(activeProjectId: String?) -> LCAgentToolExecutionOutcome {
        let projects = LCStudioProjectStore.listProjects()
        if projects.isEmpty {
            return LCAgentToolExecutionOutcome(
                content: "No Studio projects exist yet. Use create_project to scaffold a new SwiftUI project."
            )
        }
        var lines: [String] = ["Found \(projects.count) Studio project(s):"]
        for project in projects {
            let marker = (project.id == activeProjectId) ? " [ACTIVE]" : ""
            let files = LCStudioProjectStore.listRelativeFiles(projectId: project.id)
            lines.append(
                "- \(project.name)\(marker) | id=\(project.id) | bundleId=\(project.bundleIdentifier) | sdk=\(project.sdkVersion) (min iOS \(project.minimumIOSVersion)) | files=\(files.count)"
            )
        }
        return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
    }

    static func executeCreateProject(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        guard let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'name'.", isError: true)
        }
        let bundleId = args["bundle_identifier"]?.stringValue
        let template = args["template"]?.stringValue ?? "swiftui"
        let sdkVersion = args["sdk_version"]?.stringValue
        let minIOSVersion = args["minimum_ios_version"]?.stringValue
        let canonicalTemplate = LCStudioProjectStore.normalizeTemplateName(template)
        let targetTypeLabel: String
        if let multiLangTarget = LCStudioMultiLangTemplates.targetType(for: canonicalTemplate) {
            targetTypeLabel = multiLangTarget.rawValue
        } else {
            switch canonicalTemplate {
            case "module_dylib", "module_dylib_objc", "module_dylib_c":
                targetTypeLabel = "module_dylib"
            case "framework":
                targetTypeLabel = "framework"
            default:
                targetTypeLabel = "app"
            }
        }
        do {
            let project = try LCStudioProjectStore.createProject(
                name: name,
                bundleIdentifier: bundleId,
                template: canonicalTemplate,
                sdkVersion: sdkVersion,
                minimumIOSVersion: minIOSVersion
            )
            let files = LCStudioProjectStore.listRelativeFiles(projectId: project.id)
            let summary = """
            Created Studio project '\(project.name)'.
            - id: \(project.id)
            - bundleIdentifier: \(project.bundleIdentifier)
            - template: \(canonicalTemplate)
            - targetType: \(targetTypeLabel)
            - sdkVersion: \(project.sdkVersion) (min iOS \(project.minimumIOSVersion))
            - files:
            \(files.map { "  - \($0)" }.joined(separator: "\n"))
            """
            return LCAgentToolExecutionOutcome(content: summary)
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    static func executeListFiles(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard LCStudioProjectStore.loadProject(id: projectId) != nil ||
              FileManager.default.fileExists(atPath: LCStudioProjectStore.projectDirectory(id: projectId).path) else {
            return LCAgentToolExecutionOutcome(content: "Studio project '\(projectId)' not found.", isError: true)
        }

        let prefix = args["prefix"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var files = LCStudioProjectStore.listRelativeFiles(projectId: projectId)
        if !prefix.isEmpty {
            files = files.filter { $0.hasPrefix(prefix) }
        }
        if files.isEmpty {
            return LCAgentToolExecutionOutcome(content: "No files found in project '\(projectId)'\(prefix.isEmpty ? "" : " under '\(prefix)'").")
        }

        let cap = 500
        let shown = files.prefix(cap)
        var out = "Project '\(projectId)' files (\(files.count)):\n" + shown.joined(separator: "\n")
        if files.count > cap {
            out += "\n… (\(files.count - cap) more files omitted)"
        }
        return LCAgentToolExecutionOutcome(content: out)
    }

    static func executeReadFile(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let relPath = args["path"]?.stringValue, !relPath.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'path'.", isError: true)
        }

        do {
            let fileURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relPath)
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fileURL.path, isDirectory: &isDir) else {
                return LCAgentToolExecutionOutcome(content: "File not found: '\(relPath)'.", isError: true)
            }
            guard !isDir.boolValue else {
                return LCAgentToolExecutionOutcome(content: "'\(relPath)' is a directory, not a file. Use list_files instead.", isError: true)
            }

            let attrs = try fm.attributesOfItem(atPath: fileURL.path)
            let fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
            if fileSize > maxReadFileBytes {
                return LCAgentToolExecutionOutcome(
                    content: "File '\(relPath)' is \(fileSize) bytes (exceeds 2 MB text read limit).",
                    isError: true
                )
            }

            let data = try Data(contentsOf: fileURL)
            guard let text = String(data: data, encoding: .utf8) else {
                return LCAgentToolExecutionOutcome(
                    content: "File '\(relPath)' is not valid UTF-8 text (\(data.count) bytes).",
                    isError: true
                )
            }

            let allLines = text.replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init)
            let totalLines = allLines.count
            let startLine = max(1, args["start_line"]?.intValue ?? 1)
            let requestedMax = min(max(1, args["max_lines"]?.intValue ?? 300), 600)
            let endLine: Int
            if let explicitEnd = args["end_line"]?.intValue {
                endLine = min(totalLines, max(startLine, min(explicitEnd, startLine + 600 - 1)))
            } else {
                endLine = min(totalLines, startLine + requestedMax - 1)
            }

            if startLine > totalLines {
                return LCAgentToolExecutionOutcome(
                    content: "File '\(relPath)' has only \(totalLines) line(s); start_line \(startLine) is past EOF."
                )
            }

            var rendered: [String] = ["File: \(relPath) (lines \(startLine)-\(endLine) of \(totalLines))"]
            rendered.reserveCapacity(endLine - startLine + 2)
            for lineNo in startLine...endLine {
                rendered.append(String(format: "%4d | %@", lineNo, allLines[lineNo - 1]))
            }
            if endLine < totalLines {
                rendered.append("… (\(totalLines - endLine) more line(s) remaining; call read_file with start_line=\(endLine + 1))")
            }

            return LCAgentToolExecutionOutcome(content: truncateOutput(rendered.joined(separator: "\n")))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    static func executeWriteFile(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let relPath = args["path"]?.stringValue, !relPath.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'path'.", isError: true)
        }
        guard let newContent = args["content"]?.stringValue else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'content'.", isError: true)
        }

        do {
            let fileURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relPath)
            let fm = FileManager.default
            var isDir: ObjCBool = false
            let existed = fm.fileExists(atPath: fileURL.path, isDirectory: &isDir)
            if existed && isDir.boolValue {
                return LCAgentToolExecutionOutcome(content: "Cannot overwrite directory '\(relPath)' as a file.", isError: true)
            }

            let oldContent: String
            if existed, let existingData = try? Data(contentsOf: fileURL),
               let existingText = String(data: existingData, encoding: .utf8) {
                oldContent = existingText
            } else {
                oldContent = ""
            }

            let parentDir = fileURL.deletingLastPathComponent()
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

            // Re-verify resolved path after parent directory creation.
            let verifiedURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relPath)
            try newContent.write(to: verifiedURL, atomically: true, encoding: .utf8)
            LCStudioProjectStore.touchProjectUpdatedAt(id: projectId)

            let diff = LCAgentCheckpointStore.computeUnifiedDiff(
                oldText: oldContent,
                newText: newContent,
                filePath: relPath
            )
            let actionWord = existed ? "Updated" : "Created"
            var body = "\(actionWord) '\(relPath)' (+\(diff.addedLines) / -\(diff.removedLines) lines)."
            if !diff.diffPreview.isEmpty {
                body += "\n\n```diff\n\(diff.diffPreview)\n```"
            }
            return LCAgentToolExecutionOutcome(content: body, fileChange: diff)
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    static func executeEditFile(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let relPath = args["path"]?.stringValue, !relPath.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'path'.", isError: true)
        }
        guard let oldText = args["old_text"]?.stringValue, !oldText.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing or empty required parameter 'old_text'.", isError: true)
        }
        guard let newText = args["new_text"]?.stringValue else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'new_text'.", isError: true)
        }
        let replaceAll = args["replace_all"]?.boolValue ?? false

        do {
            let fileURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relPath)
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue else {
                return LCAgentToolExecutionOutcome(content: "File not found: '\(relPath)'.", isError: true)
            }

            let data = try Data(contentsOf: fileURL)
            guard let original = String(data: data, encoding: .utf8) else {
                return LCAgentToolExecutionOutcome(content: "File '\(relPath)' is not valid UTF-8 text.", isError: true)
            }

            let matchRanges = findExactRanges(of: oldText, in: original)
            if matchRanges.isEmpty {
                let lineCount = original.split(separator: "\n", omittingEmptySubsequences: false).count
                return LCAgentToolExecutionOutcome(
                    content: "Edit aborted (all-or-nothing): 'old_text' was not found in '\(relPath)' (\(lineCount) lines). Use read_file to inspect exact text and indentation.",
                    isError: true
                )
            }
            if matchRanges.count > 1 && !replaceAll {
                return LCAgentToolExecutionOutcome(
                    content: "Edit aborted (all-or-nothing): 'old_text' matched \(matchRanges.count) locations in '\(relPath)'. Include more surrounding lines to make it unique, or pass replace_all: true.",
                    isError: true
                )
            }

            let updated: String
            if replaceAll {
                updated = original.replacingOccurrences(of: oldText, with: newText)
            } else {
                var copy = original
                copy.replaceSubrange(matchRanges[0], with: newText)
                updated = copy
            }

            try updated.write(to: fileURL, atomically: true, encoding: .utf8)
            LCStudioProjectStore.touchProjectUpdatedAt(id: projectId)

            let diff = LCAgentCheckpointStore.computeUnifiedDiff(
                oldText: original,
                newText: updated,
                filePath: relPath
            )
            var body = "Edited '\(relPath)' (\(replaceAll ? matchRanges.count : 1) replacement(s), +\(diff.addedLines) / -\(diff.removedLines) lines)."
            if !diff.diffPreview.isEmpty {
                body += "\n\n```diff\n\(diff.diffPreview)\n```"
            }
            return LCAgentToolExecutionOutcome(content: body, fileChange: diff)
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    static func executeDeleteFile(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let relPath = args["path"]?.stringValue, !relPath.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'path'.", isError: true)
        }
        let normalized = relPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized == "project.json" {
            return LCAgentToolExecutionOutcome(
                content: "Refusing to delete 'project.json'. Delete the project through the project manager instead.",
                isError: true
            )
        }

        do {
            let fileURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: normalized)
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fileURL.path, isDirectory: &isDir) else {
                return LCAgentToolExecutionOutcome(content: "File not found: '\(normalized)'.", isError: true)
            }
            guard !isDir.boolValue else {
                return LCAgentToolExecutionOutcome(content: "Refusing to delete directory '\(normalized)'; specify a regular file path.", isError: true)
            }

            let oldText: String
            if let data = try? Data(contentsOf: fileURL),
               data.count <= 512 * 1024,
               let text = String(data: data, encoding: .utf8) {
                oldText = text
            } else {
                oldText = ""
            }

            try fm.removeItem(at: fileURL)
            LCStudioProjectStore.touchProjectUpdatedAt(id: projectId)

            let diff = LCAgentCheckpointStore.computeUnifiedDiff(
                oldText: oldText,
                newText: "",
                filePath: normalized
            )
            return LCAgentToolExecutionOutcome(
                content: "Deleted '\(normalized)' (-\(diff.removedLines) lines).",
                fileChange: diff
            )
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    static func executeGrepFiles(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let pattern = args["pattern"]?.stringValue, !pattern.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'pattern'.", isError: true)
        }
        let isRegex = args["is_regex"]?.boolValue ?? false
        let caseSensitive = args["case_sensitive"]?.boolValue ?? false
        let pathPrefix = args["path_prefix"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let maxResults = min(max(1, args["max_results"]?.intValue ?? 50), 50)

        var regex: NSRegularExpression?
        if isRegex {
            let options: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
            do {
                regex = try NSRegularExpression(pattern: pattern, options: options)
            } catch {
                return LCAgentToolExecutionOutcome(
                    content: "Invalid regular expression '\(pattern)': \(error.localizedDescription)",
                    isError: true
                )
            }
        }

        var files = LCStudioProjectStore.listRelativeFiles(projectId: projectId)
        if !pathPrefix.isEmpty {
            files = files.filter { $0.hasPrefix(pathPrefix) }
        }

        var matches: [String] = []
        matches.reserveCapacity(maxResults)
        var reachedCap = false
        let fm = FileManager.default

        for relPath in files {
            guard let fileURL = try? LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relPath),
                  let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                  let fileSize = (attrs[.size] as? NSNumber)?.intValue,
                  fileSize <= maxGrepFileBytes,
                  let data = try? Data(contentsOf: fileURL),
                  let text = String(data: data, encoding: .utf8) else {
                continue
            }

            let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: false)
            for (idx, lineSub) in lines.enumerated() {
                let line = String(lineSub)
                let matched: Bool
                if let regex {
                    let range = NSRange(line.startIndex..<line.endIndex, in: line)
                    matched = regex.firstMatch(in: line, options: [], range: range) != nil
                } else if caseSensitive {
                    matched = line.contains(pattern)
                } else {
                    matched = line.localizedCaseInsensitiveContains(pattern)
                }

                if matched {
                    let clippedLine = line.count > 220 ? String(line.prefix(220)) + "…" : line
                    matches.append("\(relPath):\(idx + 1): \(clippedLine)")
                    if matches.count >= maxResults {
                        reachedCap = true
                        break
                    }
                }
            }
            if reachedCap { break }
        }

        if matches.isEmpty {
            return LCAgentToolExecutionOutcome(content: "No matches found for '\(pattern)' in project '\(projectId)'.")
        }

        var output = "Found \(matches.count) match(es)\(reachedCap ? " (capped at \(maxResults))" : ""):\n"
        output += matches.joined(separator: "\n")
        return LCAgentToolExecutionOutcome(content: truncateOutput(output))
    }
}
