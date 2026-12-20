//
//  LCAgentSkillYAMLCodec.swift
//  LiveContainerSwiftUI
//
//  Disk scanning, safe path resolution, and SKILL.md YAML frontmatter parser/renderer
//  for LCAgentSkillManager.
//

import Foundation

extension LCAgentSkillManager {

    // MARK: - Disk Scanning & Path Security

    nonisolated static func scanSkillsFromDisk(
        projectRoot: URL?,
        globalSkillsRoot: URL
    ) -> [LCAgentSkillMetadata] {
        var byName: [String: LCAgentSkillMetadata] = [:]

        // Scan lowest precedence first so project skills cleanly override global skills.
        let globalSkills = scanSkillsInRoot(globalSkillsRoot, scope: .global)
        for skill in globalSkills {
            byName[skill.name] = skill
        }

        if let projectRoot {
            let claudeRoot = projectRoot
                .appendingPathComponent(".claude", isDirectory: true)
                .appendingPathComponent("skills", isDirectory: true)
            for skill in scanSkillsInRoot(claudeRoot, scope: .project) {
                byName[skill.name] = skill
            }

            let agentsRoot = projectRoot
                .appendingPathComponent(".agents", isDirectory: true)
                .appendingPathComponent("skills", isDirectory: true)
            for skill in scanSkillsInRoot(agentsRoot, scope: .project) {
                byName[skill.name] = skill
            }
        }

        return byName.values.sorted { lhs, rhs in
            lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    nonisolated static func scanSkillsInRoot(
        _ rootURL: URL,
        scope: LCAgentSkillScope
    ) -> [LCAgentSkillMetadata] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

        guard let entries = try? fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var found: [LCAgentSkillMetadata] = []
        for dirURL in entries {
            guard let values = try? dirURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true,
                  values.isSymbolicLink != true else {
                continue
            }

            let canonicalDir = dirURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard canonicalDir.hasPrefix(rootPrefix) else { continue }

            let skillFileURL = dirURL.appendingPathComponent("SKILL.md")
            guard fm.fileExists(atPath: skillFileURL.path) else { continue }

            if let fileVals = try? skillFileURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
               fileVals.isSymbolicLink == true {
                continue
            }

            guard let rawText = try? String(contentsOf: skillFileURL, encoding: .utf8),
                  let parsed = try? parseSkillMarkdown(rawText) else {
                continue
            }

            let candidateName = parsed.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidSkillName(candidateName) else { continue }

            let cleanDesc = parsed.description.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanDesc.isEmpty else { continue }
            let boundedDesc = cleanDesc.count > maxDescriptionLength
                ? String(cleanDesc.prefix(maxDescriptionLength))
                : cleanDesc

            let boundedCompat: String?
            if let compat = parsed.compatibility?.trimmingCharacters(in: .whitespacesAndNewlines), !compat.isEmpty {
                boundedCompat = compat.count > maxCompatibilityLength
                    ? String(compat.prefix(maxCompatibilityLength))
                    : compat
            } else {
                boundedCompat = nil
            }

            let item = LCAgentSkillMetadata(
                name: candidateName,
                description: boundedDesc,
                license: parsed.license?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                compatibility: boundedCompat,
                metadata: parsed.metadata,
                allowedTools: parsed.allowedTools,
                scope: scope,
                directoryURL: dirURL.standardizedFileURL,
                skillFileURL: skillFileURL.standardizedFileURL,
                hasScripts: directoryHasEntries(dirURL.appendingPathComponent("scripts", isDirectory: true)),
                hasReferences: directoryHasEntries(dirURL.appendingPathComponent("references", isDirectory: true)),
                hasAssets: directoryHasEntries(dirURL.appendingPathComponent("assets", isDirectory: true))
            )
            found.append(item)
        }

        return found
    }

    nonisolated static func directoryHasEntries(_ url: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        guard let items = try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        return !items.isEmpty
    }

    nonisolated static func listSkillResources(in skillDir: URL) -> [String] {
        let fm = FileManager.default
        let canonicalSkillDir = skillDir.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalSkillDir.hasSuffix("/") ? canonicalSkillDir : canonicalSkillDir + "/"

        let resourceFolders = ["scripts", "references", "assets"]
        var paths: [String] = []

        for folder in resourceFolders {
            let folderURL = skillDir.appendingPathComponent(folder, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            guard let enumerator = fm.enumerator(
                at: folderURL,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                continue
            }

            for case let fileURL as URL in enumerator {
                guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      vals.isSymbolicLink != true,
                      vals.isRegularFile == true else {
                    continue
                }
                let canonicalFile = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard canonicalFile.hasPrefix(rootPrefix) else { continue }
                let rel = String(canonicalFile.dropFirst(rootPrefix.count))
                if !rel.isEmpty {
                    paths.append(rel)
                    if paths.count >= maxListedResources {
                        return paths.sorted()
                    }
                }
            }
        }

        return paths.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    nonisolated static func resolveSafeSkillPath(
        relativePath: String,
        inside skillDir: URL,
        mustExist: Bool
    ) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw LCAgentSkillError.unsafeResourcePath(relativePath)
        }

        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else {
            throw LCAgentSkillError.unsafeResourcePath(relativePath)
        }
        for comp in components {
            if comp.isEmpty || comp == "." || comp == ".." {
                throw LCAgentSkillError.unsafeResourcePath(relativePath)
            }
        }

        let fm = FileManager.default
        let canonicalRootURL = skillDir.resolvingSymlinksInPath().standardizedFileURL
        let canonicalRoot = canonicalRootURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

        var cursor = canonicalRootURL
        for comp in components {
            cursor.appendPathComponent(comp)
            if fm.fileExists(atPath: cursor.path) {
                if let vals = try? cursor.resourceValues(forKeys: [.isSymbolicLinkKey]),
                   vals.isSymbolicLink == true {
                    throw LCAgentSkillError.unsafeResourcePath(relativePath)
                }
                let resolvedStep = cursor.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolvedStep.hasPrefix(rootPrefix) else {
                    throw LCAgentSkillError.unsafeResourcePath(relativePath)
                }
            }
        }

        let finalURL = cursor.standardizedFileURL
        guard finalURL.path.hasPrefix(rootPrefix) else {
            throw LCAgentSkillError.unsafeResourcePath(relativePath)
        }

        if fm.fileExists(atPath: finalURL.path) {
            let resolvedFinal = finalURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedFinal.hasPrefix(rootPrefix) else {
                throw LCAgentSkillError.unsafeResourcePath(relativePath)
            }
        } else if mustExist {
            throw LCAgentSkillError.resourceNotFound(relativePath)
        }

        return finalURL
    }

    // MARK: - SKILL.md YAML Frontmatter Parser & Renderer

    struct ParsedSkillMarkdown: Sendable {
        let name: String
        let description: String
        let license: String?
        let compatibility: String?
        let metadata: [String: String]
        let allowedTools: [String]
        let body: String
    }

    nonisolated static func parseSkillMarkdown(_ rawText: String) throws -> ParsedSkillMarkdown {
        var text = rawText
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let firstLine = lines.first,
              firstLine.trimmingCharacters(in: .whitespaces) == "---" else {
            throw LCAgentSkillError.invalidFrontmatter("File must start with '---' YAML frontmatter delimiter.")
        }

        var closingIndex: Int?
        for idx in 1..<lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "..." {
                closingIndex = idx
                break
            }
        }

        guard let endIdx = closingIndex else {
            throw LCAgentSkillError.invalidFrontmatter("Missing closing '---' frontmatter delimiter.")
        }

        let frontmatterLines = Array(lines[1..<endIdx])
        let bodyLines = (endIdx + 1 < lines.count) ? Array(lines[(endIdx + 1)...]) : []
        let body = bodyLines.joined(separator: "\n")

        var scalars: [String: String] = [:]
        var metadataMap: [String: String] = [:]
        var allowedToolsList: [String] = []

        var i = 0
        while i < frontmatterLines.count {
            let line = frontmatterLines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                i += 1
                continue
            }

            let indent = leadingSpaceCount(line)
            guard indent == 0, let colonIdx = line.firstIndex(of: ":") else {
                i += 1
                continue
            }

            let key = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces).lowercased()
            let rawValue = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)

            if key == "metadata" && rawValue.isEmpty {
                i += 1
                while i < frontmatterLines.count {
                    let subLine = frontmatterLines[i]
                    let subTrimmed = subLine.trimmingCharacters(in: .whitespaces)
                    if subTrimmed.isEmpty || subTrimmed.hasPrefix("#") {
                        i += 1
                        continue
                    }
                    if leadingSpaceCount(subLine) == 0 {
                        break
                    }
                    if let subColon = subTrimmed.firstIndex(of: ":") {
                        let subKey = unquoteYAMLScalar(String(subTrimmed[..<subColon]).trimmingCharacters(in: .whitespaces))
                        let subVal = unquoteYAMLScalar(String(subTrimmed[subTrimmed.index(after: subColon)...]).trimmingCharacters(in: .whitespaces))
                        if !subKey.isEmpty {
                            metadataMap[subKey] = subVal
                        }
                    }
                    i += 1
                }
                continue
            }

            if (key == "allowed-tools" || key == "allowed_tools") {
                if rawValue.isEmpty {
                    i += 1
                    while i < frontmatterLines.count {
                        let subLine = frontmatterLines[i]
                        let subTrimmed = subLine.trimmingCharacters(in: .whitespaces)
                        if subTrimmed.isEmpty || subTrimmed.hasPrefix("#") {
                            i += 1
                            continue
                        }
                        if leadingSpaceCount(subLine) == 0 && !subTrimmed.hasPrefix("-") {
                            break
                        }
                        if subTrimmed.hasPrefix("-") {
                            let item = unquoteYAMLScalar(String(subTrimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                            if !item.isEmpty {
                                allowedToolsList.append(item)
                            }
                        }
                        i += 1
                    }
                    continue
                } else {
                    allowedToolsList.append(contentsOf: parseAllowedToolsValue(rawValue))
                    i += 1
                    continue
                }
            }

            if rawValue == "|" || rawValue == "|-" || rawValue == "|+" ||
               rawValue == ">" || rawValue == ">-" || rawValue == ">+" {
                let isFolded = rawValue.hasPrefix(">")
                var blockLines: [String] = []
                var blockIndent: Int?
                i += 1
                while i < frontmatterLines.count {
                    let subLine = frontmatterLines[i]
                    let subTrimmed = subLine.trimmingCharacters(in: .whitespaces)
                    if subTrimmed.isEmpty {
                        blockLines.append("")
                        i += 1
                        continue
                    }
                    let subIndent = leadingSpaceCount(subLine)
                    if subIndent == 0 {
                        break
                    }
                    if blockIndent == nil {
                        blockIndent = subIndent
                    }
                    let dropCount = min(subIndent, blockIndent ?? subIndent)
                    blockLines.append(String(subLine.dropFirst(dropCount)))
                    i += 1
                }
                let joined: String
                if isFolded {
                    joined = foldYAMLBlock(blockLines)
                } else {
                    joined = blockLines.joined(separator: "\n")
                }
                scalars[key] = joined.trimmingCharacters(in: .newlines)
                continue
            }

            if !rawValue.isEmpty {
                var value = unquoteYAMLScalar(rawValue)
                // Handle plain multiline continuation lines indented under a non-quoted scalar.
                if !(rawValue.hasPrefix("\"") || rawValue.hasPrefix("'")) {
                    var continuations: [String] = [value]
                    var lookahead = i + 1
                    while lookahead < frontmatterLines.count {
                        let nextLine = frontmatterLines[lookahead]
                        let nextTrimmed = nextLine.trimmingCharacters(in: .whitespaces)
                        if nextTrimmed.isEmpty {
                            lookahead += 1
                            continue
                        }
                        if leadingSpaceCount(nextLine) > 0 && !nextTrimmed.hasPrefix("-") {
                            continuations.append(nextTrimmed)
                            lookahead += 1
                        } else {
                            break
                        }
                    }
                    value = continuations.joined(separator: " ")
                    i = lookahead
                } else {
                    i += 1
                }
                scalars[key] = value
                continue
            }

            i += 1
        }

        let name = scalars["name"] ?? ""
        let description = scalars["description"] ?? ""
        guard !name.isEmpty else {
            throw LCAgentSkillError.invalidFrontmatter("Missing required 'name' field.")
        }
        guard !description.isEmpty else {
            throw LCAgentSkillError.invalidFrontmatter("Missing required 'description' field.")
        }

        return ParsedSkillMarkdown(
            name: name,
            description: description,
            license: scalars["license"],
            compatibility: scalars["compatibility"],
            metadata: metadataMap,
            allowedTools: allowedToolsList,
            body: body
        )
    }

    nonisolated static func renderSkillMarkdown(
        name: String,
        description: String,
        license: String?,
        compatibility: String?,
        metadata: [String: String],
        allowedTools: [String],
        body: String
    ) -> String {
        var lines: [String] = ["---"]
        lines.append("name: \(yamlScalar(name))")
        lines.append("description: \(yamlScalar(description))")
        if let license, !license.isEmpty {
            lines.append("license: \(yamlScalar(license))")
        }
        if let compatibility, !compatibility.isEmpty {
            lines.append("compatibility: \(yamlScalar(compatibility))")
        }
        if !allowedTools.isEmpty {
            lines.append("allowed-tools: \(yamlScalar(allowedTools.joined(separator: " ")))")
        }
        if !metadata.isEmpty {
            lines.append("metadata:")
            for key in metadata.keys.sorted() {
                if let val = metadata[key] {
                    lines.append("  \(yamlScalar(key)): \(yamlScalar(val))")
                }
            }
        }
        lines.append("---")
        lines.append("")
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBody.isEmpty {
            lines.append(trimmedBody)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private nonisolated static func yamlScalar(_ value: String) -> String {
        let needsQuotes = value.isEmpty
            || value.hasPrefix(" ")
            || value.hasSuffix(" ")
            || value.contains("\n")
            || value.contains(":")
            || value.contains("#")
            || value.contains("\"")
            || value.contains("'")
            || value.contains("[")
            || value.contains("]")
            || value.contains("{")
            || value.contains("}")
            || value.hasPrefix("-")
            || value.hasPrefix("?")
            || value.hasPrefix("*")
            || value.hasPrefix("&")
            || value.hasPrefix("!")
            || value.hasPrefix("|")
            || value.hasPrefix(">")
        guard needsQuotes else { return value }
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }

    private nonisolated static func unquoteYAMLScalar(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.count >= 2 && trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") {
            let inner = String(trimmed.dropFirst().dropLast())
            var result = ""
            var iterator = inner.makeIterator()
            while let ch = iterator.next() {
                if ch == "\\", let escaped = iterator.next() {
                    switch escaped {
                    case "n": result.append("\n")
                    case "r": result.append("\r")
                    case "t": result.append("\t")
                    case "\"": result.append("\"")
                    case "\\": result.append("\\")
                    default:
                        result.append("\\")
                        result.append(escaped)
                    }
                } else {
                    result.append(ch)
                }
            }
            return result
        }
        if trimmed.count >= 2 && trimmed.hasPrefix("'") && trimmed.hasSuffix("'") {
            let inner = String(trimmed.dropFirst().dropLast())
            return inner.replacingOccurrences(of: "''", with: "'")
        }
        return trimmed
    }

    private nonisolated static func parseAllowedToolsValue(_ raw: String) -> [String] {
        let cleaned = unquoteYAMLScalar(raw).trimmingCharacters(in: .whitespaces)
        if cleaned.hasPrefix("[") && cleaned.hasSuffix("]") {
            let inner = String(cleaned.dropFirst().dropLast())
            return inner
                .split(separator: ",")
                .map { unquoteYAMLScalar(String($0).trimmingCharacters(in: .whitespaces)) }
                .filter { !$0.isEmpty }
        }
        return cleaned
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    private nonisolated static func foldYAMLBlock(_ lines: [String]) -> String {
        var paragraphs: [String] = []
        var current: [String] = []
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !current.isEmpty {
                    paragraphs.append(current.joined(separator: " "))
                    current.removeAll()
                }
            } else {
                current.append(line.trimmingCharacters(in: .whitespaces))
            }
        }
        if !current.isEmpty {
            paragraphs.append(current.joined(separator: " "))
        }
        return paragraphs.joined(separator: "\n")
    }

    private nonisolated static func leadingSpaceCount(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " {
                count += 1
            } else if ch == "\t" {
                count += 2
            } else {
                break
            }
        }
        return count
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
