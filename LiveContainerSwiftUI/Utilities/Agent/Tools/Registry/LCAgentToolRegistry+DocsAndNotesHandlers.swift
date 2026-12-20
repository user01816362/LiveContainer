//
//  LCAgentToolRegistry+DocsAndNotesHandlers.swift
//  LiveContainerSwiftUI
//
//  Apple DocC lookup and formatting, project notes persistence, and structured user question handlers.
//

import Foundation

extension LCAgentToolRegistry {
    // MARK: - Docs, Memory & Human-in-the-loop Tool Implementations

    static func executeAppleDocsLookup(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let rawPath = args["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'path'.", isError: true)
        }

        guard let normalized = normalizeAppleDocPath(rawPath) else {
            return LCAgentToolExecutionOutcome(
                content: "Invalid Apple documentation path '\(rawPath)'. Example paths: 'swiftui/view', 'foundation/urlsession'.",
                isError: true
            )
        }

        guard let url = URL(string: "https://developer.apple.com/tutorials/data/documentation/\(normalized).json") else {
            return LCAgentToolExecutionOutcome(
                content: "Could not construct Apple DocC URL for '\(normalized)'.",
                isError: true
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("LiveContainerStudio/1.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 404 {
                    return LCAgentToolExecutionOutcome(
                        content: "Apple documentation not found for '\(normalized)' (HTTP 404). Check lowercase framework/symbol spelling (e.g., 'swiftui/navigationstack', 'uikit/uiviewcontroller').",
                        isError: true
                    )
                }
                if !(200...299).contains(http.statusCode) {
                    return LCAgentToolExecutionOutcome(
                        content: "Apple documentation request failed with HTTP \(http.statusCode) for '\(normalized)'.",
                        isError: true
                    )
                }
            }

            let markdown = formatAppleDocCJSON(data: data, docPath: normalized)
            return LCAgentToolExecutionOutcome(content: truncateUTF8Bytes(markdown, maxBytes: maxAppleDocsBytes))
        } catch {
            return LCAgentToolExecutionOutcome(
                content: "Failed to fetch Apple docs for '\(normalized)': \(error.localizedDescription)",
                isError: true
            )
        }
    }

    static func executeUpdateProjectNotes(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        let action = (args["action"]?.stringValue ?? "read").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        do {
            let notesURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: "agent/notes.md")
            let fm = FileManager.default

            switch action {
            case "read":
                guard fm.fileExists(atPath: notesURL.path) else {
                    return LCAgentToolExecutionOutcome(content: "(agent/notes.md is currently empty)")
                }
                let text = (try? String(contentsOf: notesURL, encoding: .utf8)) ?? ""
                return LCAgentToolExecutionOutcome(content: text.isEmpty ? "(agent/notes.md is currently empty)" : truncateOutput(text))

            case "write", "append":
                guard let content = args["content"]?.stringValue else {
                    return LCAgentToolExecutionOutcome(
                        content: "Missing required parameter 'content' for action '\(action)'.",
                        isError: true
                    )
                }
                try fm.createDirectory(at: notesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let verifiedURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: "agent/notes.md")
                let existing = (try? String(contentsOf: verifiedURL, encoding: .utf8)) ?? ""
                let finalContent: String
                if action == "append" && !existing.isEmpty {
                    let sep = existing.hasSuffix("\n") ? "\n" : "\n\n"
                    finalContent = existing + sep + content
                } else {
                    finalContent = content
                }
                try finalContent.write(to: verifiedURL, atomically: true, encoding: .utf8)
                LCStudioProjectStore.touchProjectUpdatedAt(id: projectId)
                return LCAgentToolExecutionOutcome(
                    content: "\(action == "append" ? "Appended to" : "Updated") agent/notes.md (\(finalContent.utf8.count) bytes)."
                )

            default:
                return LCAgentToolExecutionOutcome(
                    content: "Invalid action '\(action)'. Allowed values: 'read', 'write', 'append'.",
                    isError: true
                )
            }
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    static func executeAskUser(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        guard let rawQuestions = args["questions"]?.arrayValue, !rawQuestions.isEmpty else {
            return LCAgentToolExecutionOutcome(
                content: "ask_user requires a non-empty 'questions' array (1 to 4 questions).",
                isError: true
            )
        }

        var parsed: [LCAgentQuestion] = []
        for (idx, item) in rawQuestions.prefix(4).enumerated() {
            guard let dict = item.objectValue,
                  let prompt = dict["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !prompt.isEmpty else {
                continue
            }
            let explicitId = dict["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let questionId = (explicitId?.isEmpty == false) ? explicitId! : "q\(idx + 1)"
            let options = (dict["options"]?.arrayValue ?? []).compactMap {
                $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
            let allowFreeText = dict["allow_free_text"]?.boolValue ?? true

            parsed.append(LCAgentQuestion(
                id: questionId,
                prompt: prompt,
                options: options,
                allowFreeText: allowFreeText
            ))
        }

        guard !parsed.isEmpty else {
            return LCAgentToolExecutionOutcome(
                content: "ask_user could not parse any valid question with a non-empty 'prompt'.",
                isError: true
            )
        }

        return LCAgentToolExecutionOutcome(
            content: "Waiting for user answers to \(parsed.count) question(s).",
            isError: false,
            pendingQuestions: parsed
        )
    }

    // MARK: - Apple DocC Formatting Helpers

    private static func normalizeAppleDocPath(_ raw: String) -> String? {
        var working = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = URL(string: working), let host = parsed.host,
           host.lowercased().contains("developer.apple.com") {
            working = parsed.path
        }
        working = working.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if working.lowercased().hasPrefix("tutorials/data/documentation/") {
            working = String(working.dropFirst("tutorials/data/documentation/".count))
        } else if working.lowercased().hasPrefix("documentation/") {
            working = String(working.dropFirst("documentation/".count))
        }
        if working.lowercased().hasSuffix(".json") {
            working = String(working.dropLast(".json".count))
        }
        working = working.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        guard !working.isEmpty,
              !working.contains(".."),
              !working.contains("?"),
              !working.contains("#"),
              !working.contains("\\") else {
            return nil
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/-_().,:"))
        guard working.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return nil
        }
        return working
    }

    private static func formatAppleDocCJSON(data: Data, docPath: String) -> String {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return "Unable to parse Apple DocC JSON for '\(docPath)'."
        }

        let metadata = root["metadata"] as? [String: Any] ?? [:]
        let title = (metadata["title"] as? String) ?? docPath
        let roleHeading = metadata["roleHeading"] as? String
        let references = root["references"] as? [String: [String: Any]] ?? [:]

        var lines: [String] = []
        if let roleHeading, !roleHeading.isEmpty {
            lines.append("# \(title) (\(roleHeading))")
        } else {
            lines.append("# \(title)")
        }
        lines.append("URL: https://developer.apple.com/documentation/\(docPath)")

        if let platforms = metadata["platforms"] as? [[String: Any]], !platforms.isEmpty {
            let platStrs = platforms.compactMap { plat -> String? in
                guard let name = plat["name"] as? String else { return nil }
                let ver = plat["introducedAt"] as? String
                let deprecated = (plat["deprecated"] as? Bool) == true ? " (deprecated)" : ""
                return ver.map { "\(name) \($0)+\(deprecated)" } ?? "\(name)\(deprecated)"
            }
            if !platStrs.isEmpty {
                lines.append("Availability: \(platStrs.joined(separator: ", "))")
            }
        }

        if let abstract = root["abstract"] as? [[String: Any]] {
            let summaryText = flattenDocCInline(abstract, references: references).trimmingCharacters(in: .whitespacesAndNewlines)
            if !summaryText.isEmpty {
                lines.append("")
                lines.append(summaryText)
            }
        }

        if let sections = root["primaryContentSections"] as? [[String: Any]] {
            for section in sections {
                let kind = (section["kind"] as? String) ?? ""
                switch kind {
                case "declarations":
                    if let declarations = section["declarations"] as? [[String: Any]] {
                        var declBlocks: [String] = []
                        for decl in declarations {
                            if let tokens = decl["tokens"] as? [[String: Any]] {
                                let text = tokens.compactMap { $0["text"] as? String }.joined()
                                if !text.isEmpty {
                                    declBlocks.append(text)
                                }
                            }
                        }
                        if !declBlocks.isEmpty {
                            lines.append("")
                            lines.append("## Declaration")
                            lines.append("```swift")
                            lines.append(declBlocks.joined(separator: "\n"))
                            lines.append("```")
                        }
                    }

                case "parameters":
                    if let params = section["parameters"] as? [[String: Any]], !params.isEmpty {
                        lines.append("")
                        lines.append("## Parameters")
                        for param in params {
                            let pName = (param["name"] as? String) ?? "param"
                            let pContent = flattenDocCContentBlocks(
                                param["content"] as? [[String: Any]] ?? [],
                                references: references
                            )
                            lines.append("- `\(pName)`: \(pContent)")
                        }
                    }

                case "content":
                    let blockText = flattenDocCContentBlocks(
                        section["content"] as? [[String: Any]] ?? [],
                        references: references
                    )
                    if !blockText.isEmpty {
                        lines.append("")
                        lines.append("## Overview")
                        lines.append(blockText)
                    }

                default:
                    break
                }
            }
        }

        if let topics = root["topicSections"] as? [[String: Any]], !topics.isEmpty {
            lines.append("")
            lines.append("## Topics")
            for topic in topics.prefix(8) {
                if let topicTitle = topic["title"] as? String, !topicTitle.isEmpty {
                    lines.append("### \(topicTitle)")
                }
                let ids = (topic["identifiers"] as? [String]) ?? []
                for identifier in ids.prefix(12) {
                    if let ref = references[identifier] {
                        let refTitle = (ref["title"] as? String) ?? identifier
                        let refAbstract = flattenDocCInline(
                            ref["abstract"] as? [[String: Any]] ?? [],
                            references: references
                        ).trimmingCharacters(in: .whitespacesAndNewlines)
                        let urlSuffix = (ref["url"] as? String).map { " (`\($0)`)" } ?? ""
                        if refAbstract.isEmpty {
                            lines.append("- \(refTitle)\(urlSuffix)")
                        } else {
                            lines.append("- \(refTitle)\(urlSuffix): \(refAbstract)")
                        }
                    } else {
                        lines.append("- \(identifier)")
                    }
                }
            }
        }

        return lines.joined(separator: "\n")
    }

    private static func flattenDocCInline(
        _ nodes: [[String: Any]],
        references: [String: [String: Any]]
    ) -> String {
        var result = ""
        for node in nodes {
            let type = (node["type"] as? String) ?? ""
            switch type {
            case "text":
                result += (node["text"] as? String) ?? ""
            case "codeVoice":
                if let code = node["code"] as? String {
                    result += "`\(code)`"
                }
            case "reference":
                if let id = node["identifier"] as? String,
                   let ref = references[id],
                   let title = ref["title"] as? String {
                    result += "`\(title)`"
                } else if let text = node["text"] as? String {
                    result += text
                }
            case "emphasis", "strong", "newTerm":
                if let inner = node["inlineContent"] as? [[String: Any]] {
                    result += flattenDocCInline(inner, references: references)
                }
            default:
                if let text = node["text"] as? String {
                    result += text
                } else if let inner = node["inlineContent"] as? [[String: Any]] {
                    result += flattenDocCInline(inner, references: references)
                }
            }
        }
        return result
    }

    private static func flattenDocCContentBlocks(
        _ blocks: [[String: Any]],
        references: [String: [String: Any]]
    ) -> String {
        var parts: [String] = []
        for block in blocks {
            let type = (block["type"] as? String) ?? ""
            switch type {
            case "heading":
                if let text = block["text"] as? String {
                    parts.append("### \(text)")
                }
            case "paragraph":
                if let inline = block["inlineContent"] as? [[String: Any]] {
                    let text = flattenDocCInline(inline, references: references).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { parts.append(text) }
                }
            case "codeListing":
                if let codeLines = block["code"] as? [String] {
                    let lang = (block["syntax"] as? String) ?? "swift"
                    parts.append("```\(lang)\n\(codeLines.joined(separator: "\n"))\n```")
                }
            case "unorderedList", "orderedList":
                if let items = block["items"] as? [[String: Any]] {
                    for item in items {
                        let sub = flattenDocCContentBlocks(
                            item["content"] as? [[String: Any]] ?? [],
                            references: references
                        )
                        if !sub.isEmpty {
                            parts.append("- \(sub)")
                        }
                    }
                }
            case "aside":
                let style = (block["style"] as? String)?.capitalized ?? "Note"
                let sub = flattenDocCContentBlocks(
                    block["content"] as? [[String: Any]] ?? [],
                    references: references
                )
                if !sub.isEmpty {
                    parts.append("> **\(style):** \(sub)")
                }
            default:
                break
            }
        }
        return parts.joined(separator: "\n\n")
    }
}
