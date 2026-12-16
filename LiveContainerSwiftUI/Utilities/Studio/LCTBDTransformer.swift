//
//  LCTBDTransformer.swift
//  LiveContainerSwiftUI
//
//  Pure Swift Text-Based Dylib (.tbd) normalizer for iOS 27.2+ SDKs.
//  Strips unsupported `arm64e.x1-*` target triples (e.g. `arm64e.x1-ios`) and
//  ensures `arm64-ios` is present whenever `arm64e-ios` or `arm64e-maccatalyst`
//  appears, preserving compatibility with LLVM TextAPI and ld64.lld.
//

import Foundation

enum LCTBDTransformer: Sendable {

    // MARK: - Public API

    /// Normalizes a single `.tbd` document (TBD v5 JSON or TBD v3/v4 YAML).
    /// Returns the original text untouched with `changed == false` if no
    /// modifications were required.
    static func transformTBDText(_ text: String) -> (output: String, changed: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (text, false)
        }

        if trimmed.hasPrefix("{") || trimmed.contains("\"tapi_tbd_version\"") {
            return transformJSONTBD(text)
        }

        if trimmed.hasPrefix("--- !tapi-tbd")
            || trimmed.contains("\n--- !tapi-tbd")
            || trimmed.contains("\r\n--- !tapi-tbd")
            || trimmed.contains("tbd-version:")
            || trimmed.contains("targets:") {
            return transformYAMLTBD(text)
        }

        return (text, false)
    }

    /// Recursively normalizes all non-symlink `.tbd` files under `sdkURL`.
    /// Writes modified files atomically, respects Swift Task cancellation,
    /// and returns the number of `.tbd` files modified.
    static func normalizeSDKDirectory(at sdkURL: URL) throws -> Int {
        try Task.checkCancellation()

        let fm = FileManager()
        let resourceKeys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey]
        guard let enumerator = fm.enumerator(
            at: sdkURL,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [],
            errorHandler: nil
        ) else {
            return 0
        }

        var modifiedCount = 0

        for case let fileURL as URL in enumerator {
            try Task.checkCancellation()

            guard fileURL.pathExtension.lowercased() == "tbd" else {
                continue
            }

            let values = try? fileURL.resourceValues(forKeys: resourceKeys)
            if values?.isSymbolicLink == true {
                continue
            }
            guard values?.isRegularFile == true else {
                continue
            }

            guard let data = try? Data(contentsOf: fileURL),
                  let text = String(data: data, encoding: .utf8) else {
                continue
            }

            let (output, changed) = transformTBDText(text)
            if changed {
                try Data(output.utf8).write(to: fileURL, options: .atomic)
                modifiedCount += 1
            }
        }

        return modifiedCount
    }

    // MARK: - Target Normalization Rules

    private static func cleanTargetToken(_ rawTarget: String) -> String {
        rawTarget
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            .lowercased()
    }

    private static func isUnsupportedArm64eX1Target(_ rawTarget: String) -> Bool {
        let cleaned = cleanTargetToken(rawTarget)
        return cleaned == "arm64e.x1" || cleaned.hasPrefix("arm64e.x1-")
    }

    private static func normalizeTargetsArray(_ targets: [String]) -> (targets: [String], changed: Bool) {
        var result: [String] = []
        result.reserveCapacity(targets.count + 1)
        var changed = false

        for target in targets {
            if isUnsupportedArm64eX1Target(target) {
                changed = true
                continue
            }
            result.append(target)
        }

        let cleanedSet = Set(result.map(cleanTargetToken))
        let hasArm64eTrigger = cleanedSet.contains("arm64e-ios") || cleanedSet.contains("arm64e-maccatalyst")
        let hasArm64IOS = cleanedSet.contains("arm64-ios")

        if hasArm64eTrigger && !hasArm64IOS {
            let quote: String
            if let quotedSample = result.first(where: {
                let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.hasPrefix("'") || t.hasPrefix("\"")
            }) {
                let t = quotedSample.trimmingCharacters(in: .whitespacesAndNewlines)
                quote = t.hasPrefix("'") ? "'" : "\""
            } else {
                quote = ""
            }

            let inserted = "\(quote)arm64-ios\(quote)"
            if let insertIndex = result.firstIndex(where: {
                let cleaned = cleanTargetToken($0)
                return cleaned == "arm64e-ios" || cleaned == "arm64e-maccatalyst"
            }) {
                result.insert(inserted, at: insertIndex)
            } else {
                result.append(inserted)
            }
            changed = true
        }

        return (result, changed)
    }

    // MARK: - TBD v5 JSON Transformer

    private static func transformJSONTBD(_ text: String) -> (output: String, changed: Bool) {
        guard let data = text.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              let rootDict = jsonObject as? [String: Any] else {
            return (text, false)
        }

        var changed = false
        let transformed = transformJSONDictionary(rootDict, changed: &changed)
        guard changed else {
            return (text, false)
        }

        let writeOptions: JSONSerialization.WritingOptions = [
            .prettyPrinted,
            .sortedKeys,
            .withoutEscapingSlashes
        ]
        guard let outputData = try? JSONSerialization.data(withJSONObject: transformed, options: writeOptions),
              var outputString = String(data: outputData, encoding: .utf8) else {
            return (text, false)
        }

        if text.hasSuffix("\r\n") {
            outputString = outputString.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n"
        } else if text.hasSuffix("\n") {
            outputString += "\n"
        }

        return (outputString, true)
    }

    private static func transformJSONDictionary(
        _ dict: [String: Any],
        changed: inout Bool
    ) -> [String: Any] {
        var result = dict

        for (key, value) in dict {
            if key == "targets", let targets = value as? [String] {
                let (normalized, didChange) = normalizeTargetsArray(targets)
                if didChange {
                    result[key] = normalized
                    changed = true
                }
            } else if key == "target_info", let entries = value as? [[String: Any]] {
                let (normalized, didChange) = normalizeJSONTargetInfo(entries)
                if didChange {
                    result[key] = normalized
                    changed = true
                }
            } else if key == "uuids", let entries = value as? [[String: Any]] {
                let filtered = entries.filter { entry in
                    guard let target = entry["target"] as? String else { return true }
                    return !isUnsupportedArm64eX1Target(target)
                }
                if filtered.count != entries.count {
                    result[key] = filtered
                    changed = true
                }
            } else if let nestedDict = value as? [String: Any] {
                let transformedNested = transformJSONDictionary(nestedDict, changed: &changed)
                result[key] = transformedNested
            } else if let nestedArray = value as? [Any] {
                let transformedArray = transformJSONArray(nestedArray, changed: &changed)
                result[key] = transformedArray
            }
        }

        return result
    }

    private static func transformJSONArray(
        _ array: [Any],
        changed: inout Bool
    ) -> [Any] {
        var result: [Any] = []
        result.reserveCapacity(array.count)

        for element in array {
            if let dict = element as? [String: Any] {
                let hadNonEmptyTargets = (dict["targets"] as? [String]).map { !$0.isEmpty } ?? false
                let transformedDict = transformJSONDictionary(dict, changed: &changed)

                // If a target-scoped section only existed for arm64e.x1-* targets and
                // now has an empty targets array, omit the empty section to keep TBD v5 valid.
                if hadNonEmptyTargets,
                   let updatedTargets = transformedDict["targets"] as? [String],
                   updatedTargets.isEmpty {
                    changed = true
                    continue
                }
                result.append(transformedDict)
            } else if let nestedArray = element as? [Any] {
                result.append(transformJSONArray(nestedArray, changed: &changed))
            } else {
                result.append(element)
            }
        }

        return result
    }

    private static func normalizeJSONTargetInfo(
        _ entries: [[String: Any]]
    ) -> (entries: [[String: Any]], changed: Bool) {
        var result: [[String: Any]] = []
        result.reserveCapacity(entries.count + 1)
        var changed = false

        for entry in entries {
            if let target = entry["target"] as? String, isUnsupportedArm64eX1Target(target) {
                changed = true
                continue
            }
            result.append(entry)
        }

        let targetNames = Set(result.compactMap { ($0["target"] as? String).map(cleanTargetToken) })
        let hasArm64eTrigger = targetNames.contains("arm64e-ios") || targetNames.contains("arm64e-maccatalyst")
        let hasArm64IOS = targetNames.contains("arm64-ios")

        if hasArm64eTrigger && !hasArm64IOS,
           let templateIndex = result.firstIndex(where: {
               guard let target = $0["target"] as? String else { return false }
               let cleaned = cleanTargetToken(target)
               return cleaned == "arm64e-ios" || cleaned == "arm64e-maccatalyst"
           }) {
            var arm64Entry = result[templateIndex]
            arm64Entry["target"] = "arm64-ios"
            result.insert(arm64Entry, at: templateIndex)
            changed = true
        }

        return (result, changed)
    }

    // MARK: - TBD v3 / v4 YAML Transformer

    private static func transformYAMLTBD(_ text: String) -> (output: String, changed: Bool) {
        let usesCRLF = text.contains("\r\n")
        let normalizedNewlines = usesCRLF ? text.replacingOccurrences(of: "\r\n", with: "\n") : text
        let lines = normalizedNewlines.components(separatedBy: "\n")

        var outputLines: [String] = []
        outputLines.reserveCapacity(lines.count)
        var changed = false
        var index = 0

        while index < lines.count {
            let line = lines[index]
            let indent = leadingSpaceCount(in: line)
            let afterIndent = line.dropFirst(indent)

            // 1. Strip `- target: arm64e.x1-*` entries (e.g. inside `uuids:`).
            if let singleTarget = parseListSingleTargetLine(afterIndent),
               isUnsupportedArm64eX1Target(singleTarget) {
                changed = true
                index = skipIndentedBlock(lines: lines, startAfter: index, baseIndent: indent)
                continue
            }

            // 2. Transform `targets:` or `- targets:` (single-line flow, multi-line flow, or block sequence).
            if let match = parseTargetsKeyLine(line: line, indent: indent) {
                if match.remainder.hasPrefix("[") {
                    var endIndex = index
                    var combined = match.remainder
                    while !combined.contains("]"), endIndex + 1 < lines.count {
                        endIndex += 1
                        combined += " " + lines[endIndex].trimmingCharacters(in: .whitespaces)
                    }

                    if let openIdx = combined.firstIndex(of: "["),
                       let closeIdx = combined.firstIndex(of: "]"),
                       openIdx < closeIdx {
                        let innerStart = combined.index(after: openIdx)
                        let innerContent = String(combined[innerStart..<closeIdx])
                        let trailingSuffix = String(combined[combined.index(after: closeIdx)...])

                        let rawItems = innerContent
                            .split(separator: ",")
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }

                        let (normalized, didChange) = normalizeTargetsArray(rawItems)
                        if didChange {
                            changed = true
                            if normalized.isEmpty && match.isListItem && !rawItems.isEmpty {
                                index = skipIndentedBlock(lines: lines, startAfter: endIndex, baseIndent: indent)
                            } else {
                                let formattedList = normalized.isEmpty
                                    ? "[]"
                                    : "[ \(normalized.joined(separator: ", ")) ]"
                                outputLines.append(match.prefix + formattedList + trailingSuffix)
                                index = endIndex + 1
                            }
                            continue
                        } else {
                            outputLines.append(contentsOf: lines[index...endIndex])
                            index = endIndex + 1
                            continue
                        }
                    }
                } else if match.remainder.isEmpty || match.remainder.hasPrefix("#") {
                    // Block sequence under `targets:`
                    let minChildIndent = match.isListItem ? (indent + 1) : indent
                    var childIndex = index + 1
                    var childIndent: Int?
                    var rawItems: [String] = []

                    while childIndex < lines.count {
                        let candidate = lines[childIndex]
                        let trimmedCandidate = candidate.trimmingCharacters(in: .whitespaces)
                        if trimmedCandidate.isEmpty || trimmedCandidate == "---" || trimmedCandidate == "..." {
                            break
                        }
                        let cIndent = leadingSpaceCount(in: candidate)
                        let cRest = candidate.dropFirst(cIndent)
                        guard cIndent >= minChildIndent, cRest.hasPrefix("- ") else {
                            break
                        }
                        if let expectedIndent = childIndent, cIndent != expectedIndent {
                            break
                        }
                        childIndent = cIndent
                        let itemValue = String(cRest.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                        rawItems.append(itemValue)
                        childIndex += 1
                    }

                    if !rawItems.isEmpty, let itemIndent = childIndent {
                        let (normalized, didChange) = normalizeTargetsArray(rawItems)
                        if didChange {
                            changed = true
                            if normalized.isEmpty && match.isListItem {
                                index = skipIndentedBlock(lines: lines, startAfter: childIndex - 1, baseIndent: indent)
                            } else {
                                outputLines.append(line)
                                let itemPrefix = String(repeating: " ", count: itemIndent) + "- "
                                for item in normalized {
                                    outputLines.append(itemPrefix + item)
                                }
                                index = childIndex
                            }
                            continue
                        } else {
                            outputLines.append(contentsOf: lines[index..<childIndex])
                            index = childIndex
                            continue
                        }
                    }
                }
            }

            outputLines.append(line)
            index += 1
        }

        guard changed else {
            return (text, false)
        }

        let separator = usesCRLF ? "\r\n" : "\n"
        return (outputLines.joined(separator: separator), true)
    }

    private struct TargetsKeyMatch {
        let isListItem: Bool
        let prefix: String
        let remainder: String
    }

    private static func leadingSpaceCount(in line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " {
                count += 1
            } else {
                break
            }
        }
        return count
    }

    private static func parseListSingleTargetLine(_ afterIndent: Substring) -> String? {
        guard afterIndent.hasPrefix("- ") else { return nil }
        let afterDash = afterIndent.dropFirst(2).drop(while: { $0 == " " })
        guard afterDash.hasPrefix("target:") else { return nil }
        let afterKey = afterDash.dropFirst("target:".count)
        let value = afterKey
            .split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        return value.isEmpty ? nil : value
    }

    private static func parseTargetsKeyLine(line: String, indent: Int) -> TargetsKeyMatch? {
        var cursor = line.index(line.startIndex, offsetBy: indent)
        var isListItem = false

        if line[cursor...].hasPrefix("- ") {
            isListItem = true
            cursor = line.index(cursor, offsetBy: 2)
            while cursor < line.endIndex && line[cursor] == " " {
                cursor = line.index(after: cursor)
            }
        }

        guard line[cursor...].hasPrefix("targets:") else {
            return nil
        }

        let afterKey = line.index(cursor, offsetBy: "targets:".count)
        var valueStart = afterKey
        while valueStart < line.endIndex && (line[valueStart] == " " || line[valueStart] == "\t") {
            valueStart = line.index(after: valueStart)
        }

        let rawPrefix = String(line[..<valueStart])
        let prefix = (valueStart == afterKey) ? (rawPrefix + " ") : rawPrefix
        let remainder = String(line[valueStart...])
        return TargetsKeyMatch(isListItem: isListItem, prefix: prefix, remainder: remainder)
    }

    private static func skipIndentedBlock(lines: [String], startAfter: Int, baseIndent: Int) -> Int {
        var next = startAfter + 1
        while next < lines.count {
            let candidate = lines[next]
            let trimmed = candidate.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("---") || trimmed == "..." {
                break
            }
            if leadingSpaceCount(in: candidate) <= baseIndent {
                break
            }
            next += 1
        }
        return next
    }
}
