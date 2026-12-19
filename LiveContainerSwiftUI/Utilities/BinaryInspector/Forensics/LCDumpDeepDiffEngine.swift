//
//  LCDumpDeepDiffEngine.swift
//  LiveContainerSwiftUI
//
//  Deep structural diff engine comparing two persisted Binary Inspector dumps
//  across Objective-C classes & methods, Swift types, exported/symtab symbols,
//  strings, Info.plist metadata, Mach-O segment sizes, entitlements, and dylibs.
//

import Foundation

/// Computes deep structural diffs between two persisted LiveContainer dump directories.
enum LCDumpDeepDiffEngine {
    private static let maxModifiedClasses = 500
    private static let maxInspectedHeaderPairs = 3_000
    private static let maxMethodsPerClass = 100
    private static let maxScannedSymbols = 150_000
    private static let maxScannedStrings = 120_000
    private static let maxDiffItems = 1_500
    private static let maxHeaderBytes = 2 * 1024 * 1024
    private static let maxJSONBytes = 16 * 1024 * 1024

    private struct DiffSnapshot {
        var objcClasses = Set<String>()
        var objcHeaderPaths: [String: URL] = [:]
        var objcFallbackSelectors: [String: Set<String>] = [:]
        var swiftTypes = Set<String>()
        var entitlements = Set<String>()
        var dylibs = Set<String>()
        var symbols = Set<String>()
        var strings = Set<String>()
        var segmentSizes: [String: UInt64] = [:]
        var infoPlistEntries: [String: String] = [:]
    }

    /// Computes a full deep diff summary comparing `oldDir`/`oldManifest` to `newDir`/`newManifest`.
    static func computeDiff(
        oldDir: URL, oldManifest: LCDumpManifest,
        newDir: URL, newManifest: LCDumpManifest,
        createdAt: Date = LCDumpJSON.now()
    ) throws -> LCDumpDiffSummary {
        try Task.checkCancellation()
        let oldSnap = try collectSnapshot(dumpDir: oldDir, manifest: oldManifest)
        try Task.checkCancellation()
        let newSnap = try collectSnapshot(dumpDir: newDir, manifest: newManifest)
        try Task.checkCancellation()

        let addedObjC = Array(newSnap.objcClasses.subtracting(oldSnap.objcClasses)).sorted()
        let removedObjC = Array(oldSnap.objcClasses.subtracting(newSnap.objcClasses)).sorted()
        let (modifiedObjC, truncatedObjCHeaderPairs) = try computeModifiedObjCClasses(oldSnap: oldSnap, newSnap: newSnap)

        let addedSwift = Array(newSnap.swiftTypes.subtracting(oldSnap.swiftTypes)).sorted()
        let removedSwift = Array(oldSnap.swiftTypes.subtracting(newSnap.swiftTypes)).sorted()
        let addedEnts = Array(newSnap.entitlements.subtracting(oldSnap.entitlements)).sorted()
        let removedEnts = Array(oldSnap.entitlements.subtracting(newSnap.entitlements)).sorted()
        let addedDylibs = Array(newSnap.dylibs.subtracting(oldSnap.dylibs)).sorted()
        let removedDylibs = Array(oldSnap.dylibs.subtracting(newSnap.dylibs)).sorted()

        let allAddedSyms = newSnap.symbols.subtracting(oldSnap.symbols).sorted()
        let allRemovedSyms = oldSnap.symbols.subtracting(newSnap.symbols).sorted()
        let addedSyms = Array(allAddedSyms.prefix(maxDiffItems))
        let removedSyms = Array(allRemovedSyms.prefix(maxDiffItems))

        let allAddedStrs = newSnap.strings.subtracting(oldSnap.strings).sorted()
        let allRemovedStrs = oldSnap.strings.subtracting(newSnap.strings).sorted()
        let addedStrs = Array(allAddedStrs.prefix(maxDiffItems))
        let removedStrs = Array(allRemovedStrs.prefix(maxDiffItems))

        let plistChanges = computeInfoPlistChanges(old: oldSnap.infoPlistEntries, new: newSnap.infoPlistEntries)
        let segDeltas = computeSegmentSizeDeltas(old: oldSnap.segmentSizes, new: newSnap.segmentSizes)

        let markdown = renderMarkdownReport(
            oldManifest: oldManifest, newManifest: newManifest, createdAt: createdAt,
            addedObjC: addedObjC, removedObjC: removedObjC, modifiedObjC: modifiedObjC,
            truncatedObjCHeaderPairs: truncatedObjCHeaderPairs,
            addedSwift: addedSwift, removedSwift: removedSwift,
            addedEnts: addedEnts, removedEnts: removedEnts,
            addedDylibs: addedDylibs, removedDylibs: removedDylibs,
            totalAddedSyms: allAddedSyms.count, totalRemovedSyms: allRemovedSyms.count,
            addedSyms: addedSyms, removedSyms: removedSyms,
            totalAddedStrs: allAddedStrs.count, totalRemovedStrs: allRemovedStrs.count,
            addedStrs: addedStrs, removedStrs: removedStrs,
            plistChanges: plistChanges, segDeltas: segDeltas
        )

        return LCDumpDiffSummary(
            oldDumpId: oldManifest.dumpId, newDumpId: newManifest.dumpId, createdAt: createdAt,
            addedObjCClasses: addedObjC, removedObjCClasses: removedObjC,
            addedSwiftTypes: addedSwift, removedSwiftTypes: removedSwift,
            addedEntitlements: addedEnts, removedEntitlements: removedEnts,
            addedDylibs: addedDylibs, removedDylibs: removedDylibs,
            markdownReport: markdown,
            modifiedObjCClasses: modifiedObjC,
            addedSymbols: addedSyms, removedSymbols: removedSyms,
            addedStrings: addedStrs, removedStrings: removedStrs,
            infoPlistChanges: plistChanges, segmentSizeDeltas: segDeltas
        )
    }

    // MARK: - Snapshot Collection

    private static func collectSnapshot(dumpDir: URL, manifest: LCDumpManifest) throws -> DiffSnapshot {
        var snap = DiffSnapshot()
        let decoder = LCDumpJSON.makeDecoder()
        let targetsDir = dumpDir.appendingPathComponent("targets", isDirectory: true)
        snap.infoPlistEntries = loadBundleInfoPlistEntries(dumpDir: dumpDir)

        for target in manifest.targets {
            try Task.checkCancellation()
            let tDir = targetsDir.appendingPathComponent(target.slug, isDirectory: true)

            if let data = readSmallData(at: tDir.appendingPathComponent("objc/_index.json")),
               let entries = try? decoder.decode([LCDumpStoredObjCIndexEntry].self, from: data) {
                for e in entries where e.kind == "class" {
                    snap.objcClasses.insert(e.name)
                    if let rel = e.relativePath, !rel.isEmpty {
                        if snap.objcHeaderPaths[e.name] == nil {
                            snap.objcHeaderPaths[e.name] = dumpDir.appendingPathComponent(rel)
                        }
                        snap.objcFallbackSelectors.removeValue(forKey: e.name)
                    } else if snap.objcHeaderPaths[e.name] == nil, !e.sampleSelectors.isEmpty {
                        snap.objcFallbackSelectors[e.name, default: []].formUnion(e.sampleSelectors)
                    }
                }
            }
            if let data = readSmallData(at: tDir.appendingPathComponent("swift/_index.json")),
               let entries = try? decoder.decode([LCDumpStoredSwiftIndexEntry].self, from: data) {
                for e in entries { snap.swiftTypes.insert(e.name) }
            }
            if let data = readSmallData(at: tDir.appendingPathComponent("macho/codesign.json")),
               let cs = try? decoder.decode(LCDumpStoredCodeSign.self, from: data) {
                for ent in cs.entitlements { snap.entitlements.insert("\(ent.key) = \(ent.value)") }
            }
            if let data = readSmallData(at: tDir.appendingPathComponent("macho/dylibs.json")),
               let doc = try? decoder.decode(LCDumpStoredDylibsDocument.self, from: data) {
                for dep in doc.dylibs { snap.dylibs.insert(dep.path) }
            }
            if let data = readSmallData(at: tDir.appendingPathComponent("macho/segments.json")),
               let segs = try? decoder.decode([LCDumpStoredSegment].self, from: data) {
                for seg in segs where !seg.name.isEmpty {
                    snap.segmentSizes["\(target.slug):\(seg.name)"] = seg.vmSize
                }
            }
            if snap.symbols.count < maxScannedSymbols {
                collectSymbols(from: tDir.appendingPathComponent("symbols", isDirectory: true), decoder: decoder, into: &snap.symbols)
            }
            if snap.strings.count < maxScannedStrings {
                collectStrings(from: tDir.appendingPathComponent("strings", isDirectory: true), decoder: decoder, into: &snap.strings)
            }
        }
        return snap
    }

    // MARK: - Method-Level ObjC Diff

    private static func computeModifiedObjCClasses(
        oldSnap: DiffSnapshot,
        newSnap: DiffSnapshot
    ) throws -> (diffs: [LCDumpClassMethodDiff], truncatedSkippedCount: Int) {
        var diffs: [LCDumpClassMethodDiff] = []
        var inspectedHeaderPairs = 0
        var truncatedSkippedCount = 0

        for className in oldSnap.objcClasses.intersection(newSnap.objcClasses).sorted() {
            try Task.checkCancellation()
            if diffs.count >= maxModifiedClasses { break }

            let oldHeaderURL = oldSnap.objcHeaderPaths[className]
            let newHeaderURL = newSnap.objcHeaderPaths[className]
            let oldMethods: Set<String>
            let newMethods: Set<String>

            if let oldURL = oldHeaderURL, let newURL = newHeaderURL {
                if inspectedHeaderPairs >= maxInspectedHeaderPairs {
                    truncatedSkippedCount += 1
                    continue
                }
                inspectedHeaderPairs += 1

                let oldSize = (try? oldURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                let newSize = (try? newURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                if let oldSize, let newSize, oldSize == newSize {
                    if let oldData = readSmallData(at: oldURL, maxBytes: maxHeaderBytes),
                       let newData = readSmallData(at: newURL, maxBytes: maxHeaderBytes) {
                        if oldData == newData {
                            continue
                        }
                        oldMethods = extractMethods(fromHeaderData: oldData)
                        newMethods = extractMethods(fromHeaderData: newData)
                    } else {
                        oldMethods = extractMethods(headerURL: oldURL, fallback: oldSnap.objcFallbackSelectors[className])
                        newMethods = extractMethods(headerURL: newURL, fallback: newSnap.objcFallbackSelectors[className])
                    }
                } else {
                    oldMethods = extractMethods(headerURL: oldURL, fallback: oldSnap.objcFallbackSelectors[className])
                    newMethods = extractMethods(headerURL: newURL, fallback: newSnap.objcFallbackSelectors[className])
                }
            } else {
                oldMethods = extractMethods(headerURL: oldHeaderURL, fallback: oldSnap.objcFallbackSelectors[className])
                newMethods = extractMethods(headerURL: newHeaderURL, fallback: newSnap.objcFallbackSelectors[className])
            }

            guard !oldMethods.isEmpty || !newMethods.isEmpty else { continue }
            let added = Array(newMethods.subtracting(oldMethods).sorted().prefix(maxMethodsPerClass))
            let removed = Array(oldMethods.subtracting(newMethods).sorted().prefix(maxMethodsPerClass))
            if !added.isEmpty || !removed.isEmpty {
                diffs.append(LCDumpClassMethodDiff(className: className, addedMethods: added, removedMethods: removed))
            }
        }
        return (diffs, truncatedSkippedCount)
    }

    private static func extractMethods(headerURL: URL?, fallback: Set<String>?) -> Set<String> {
        if let headerURL, let data = readSmallData(at: headerURL, maxBytes: maxHeaderBytes) {
            return extractMethods(fromHeaderData: data)
        }
        return fallback ?? []
    }

    private static func extractMethods(fromHeaderData data: Data) -> Set<String> {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        var methods = Set<String>()
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let t = rawLine.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("- (") || t.hasPrefix("+ (") || t.hasPrefix("-(") || t.hasPrefix("+(") else { continue }
            let clean = t.range(of: "//").map { t[..<$0.lowerBound].trimmingCharacters(in: .whitespaces) } ?? t
            if !clean.isEmpty { methods.insert(clean) }
        }
        return methods
    }

    // MARK: - Symbols, Strings, Info.plist & Segments

    private static func collectSymbols(from dir: URL, decoder: JSONDecoder, into results: inout Set<String>) {
        let fm = FileManager.default
        var loadedAny = false
        for file in [dir.appendingPathComponent("exports.jsonl"), dir.appendingPathComponent("symtab.jsonl")]
        where fm.fileExists(atPath: file.path) {
            loadedAny = true
            streamJSONLines(at: file, remainingCap: maxScannedSymbols - results.count) { lineData in
                if let row = try? decoder.decode(LCDumpStoredSymbolLine.self, from: lineData) {
                    let label = row.demangledName.isEmpty ? row.rawName : row.demangledName
                    if !label.isEmpty { results.insert(label) }
                }
            }
            if results.count >= maxScannedSymbols { return }
        }
        if !loadedAny, let data = readSmallData(at: dir.appendingPathComponent("symbols.json")),
           let rows = try? decoder.decode([LCDumpStoredSymbolLine].self, from: data) {
            for row in rows {
                if results.count >= maxScannedSymbols { break }
                let label = row.demangledName.isEmpty ? row.rawName : row.demangledName
                if !label.isEmpty { results.insert(label) }
            }
        }
    }

    private static func collectStrings(from dir: URL, decoder: JSONDecoder, into results: inout Set<String>) {
        let allJSONL = dir.appendingPathComponent("all.jsonl")
        if FileManager.default.fileExists(atPath: allJSONL.path) {
            streamJSONLines(at: allJSONL, remainingCap: maxScannedStrings - results.count) { lineData in
                if let row = try? decoder.decode(LCDumpStoredStringLine.self, from: lineData) {
                    let t = row.value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if t.count >= 4 && t.count <= 240 { results.insert(t) }
                }
            }
            return
        }
        if let data = readSmallData(at: dir.appendingPathComponent("strings.json")),
           let rows = try? decoder.decode([LCDumpStoredStringLine].self, from: data) {
            for row in rows {
                if results.count >= maxScannedStrings { break }
                let t = row.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.count >= 4 && t.count <= 240 { results.insert(t) }
            }
            return
        }
        for name in ["urls.txt", "schemes.txt", "paths.txt", "identifiers.txt"] {
            guard let data = readSmallData(at: dir.appendingPathComponent(name), maxBytes: 4 * 1024 * 1024),
                  let text = String(data: data, encoding: .utf8) else { continue }
            for rawLine in text.split(whereSeparator: \.isNewline) {
                if results.count >= maxScannedStrings { break }
                let t = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty && t.count <= 240 { results.insert(t) }
            }
        }
    }

    private static func loadBundleInfoPlistEntries(dumpDir: URL) -> [String: String] {
        let bundleDir = dumpDir.appendingPathComponent("bundle", isDirectory: true)
        if let data = readSmallData(at: bundleDir.appendingPathComponent("Info.plist"), maxBytes: 4 * 1024 * 1024),
           let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            return flattenDictionary(dict)
        }
        for fallback in ["info_plist.json", "info.json"] {
            if let data = readSmallData(at: bundleDir.appendingPathComponent(fallback), maxBytes: 4 * 1024 * 1024),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return flattenDictionary(dict)
            }
        }
        return [:]
    }

    private static func flattenDictionary(_ dict: [String: Any]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: dict.keys.sorted().map { ($0, describePlistObject(dict[$0])) })
    }

    private static func describePlistObject(_ obj: Any?) -> String {
        switch obj {
        case let b as Bool: return b ? "true" : "false"
        case let s as String: return s.count <= 160 ? s : String(s.prefix(157)) + "…"
        case let n as NSNumber:
            return CFGetTypeID(n) == CFBooleanGetTypeID() ? (n.boolValue ? "true" : "false") : n.stringValue
        case let arr as [Any]:
            let tail = arr.count > 16 ? ", …(\(arr.count) total)" : ""
            return "[\(arr.prefix(16).map { describePlistObject($0) }.joined(separator: ", "))\(tail)]"
        case let dict as [String: Any]:
            let pairs = dict.keys.sorted().prefix(12).map { "\($0)=\(describePlistObject(dict[$0]))" }
            let tail = dict.count > 12 ? ", …(\(dict.count) keys)" : ""
            return "{\(pairs.joined(separator: "; "))\(tail)}"
        case let data as Data: return "<\(data.count) bytes>"
        case let date as Date: return ISO8601DateFormatter().string(from: date)
        default: return ""
        }
    }

    private static func computeInfoPlistChanges(old: [String: String], new: [String: String]) -> [String] {
        Set(old.keys).union(new.keys).sorted().compactMap { key in
            switch (old[key], new[key]) {
            case (nil, let nv?): return "+ \(key): \(nv)"
            case (let ov?, nil): return "- \(key): \(ov)"
            case (let ov?, let nv?) where ov != nv: return "~ \(key): \(ov) -> \(nv)"
            default: return nil
            }
        }
    }

    private static func computeSegmentSizeDeltas(old: [String: UInt64], new: [String: UInt64]) -> [String] {
        Set(old.keys).union(new.keys).sorted().compactMap { key in
            let parts = key.split(separator: ":", maxSplits: 1)
            let label = parts.count == 2 ? "[\(parts[0])] \(parts[1])" : key
            switch (old[key], new[key]) {
            case (nil, let nv?): return "\(label): added (\(formatBytes(nv)))"
            case (let ov?, nil): return "\(label): removed (was \(formatBytes(ov)))"
            case (let ov?, let nv?) where ov != nv:
                let sign = nv >= ov ? "+" : "-"
                let absDiff = nv >= ov ? (nv - ov) : (ov - nv)
                return "\(label): \(sign)\(formatBytes(absDiff)) (\(formatBytes(ov)) -> \(formatBytes(nv)))"
            default: return nil
            }
        }
    }

    private static func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
    }

    private static func readSmallData(at url: URL, maxBytes: Int = maxJSONBytes) -> Data? {
        guard let reader = try? LCBoundedFileReader(url: url), reader.fileSize <= UInt64(maxBytes) else { return nil }
        return try? reader.readData(offset: 0, count: Int(reader.fileSize))
    }

    private static func streamJSONLines(at url: URL, remainingCap: Int, onLine: (Data) -> Void) {
        guard remainingCap > 0, let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        var pending = Data()
        pending.reserveCapacity(4_096)
        var processed = 0
        while processed < remainingCap && !Task.isCancelled {
            guard let chunk = try? handle.read(upToCount: 65_536), !chunk.isEmpty else { break }
            var cursor = chunk.startIndex
            while cursor < chunk.endIndex && processed < remainingCap {
                if let nl = chunk[cursor...].firstIndex(of: 0x0A) {
                    pending.append(contentsOf: chunk[cursor..<nl])
                    if !pending.isEmpty { onLine(pending); processed += 1 }
                    pending.removeAll(keepingCapacity: true)
                    cursor = chunk.index(after: nl)
                } else {
                    if pending.count < 65_536 { pending.append(contentsOf: chunk[cursor...]) }
                    break
                }
            }
        }
        if !pending.isEmpty && processed < remainingCap { onLine(pending) }
    }

    // MARK: - Markdown Report Renderer

    private static func renderMarkdownReport(
        oldManifest: LCDumpManifest, newManifest: LCDumpManifest, createdAt: Date,
        addedObjC: [String], removedObjC: [String], modifiedObjC: [LCDumpClassMethodDiff],
        truncatedObjCHeaderPairs: Int,
        addedSwift: [String], removedSwift: [String],
        addedEnts: [String], removedEnts: [String],
        addedDylibs: [String], removedDylibs: [String],
        totalAddedSyms: Int, totalRemovedSyms: Int, addedSyms: [String], removedSyms: [String],
        totalAddedStrs: Int, totalRemovedStrs: Int, addedStrs: [String], removedStrs: [String],
        plistChanges: [String], segDeltas: [String]
    ) -> String {
        let iso = ISO8601DateFormatter()
        var lines: [String] = [
            "# Deep Structural Dump Diff — \(oldManifest.displayName)", "",
            "- **Baseline (Old)**: `\(oldManifest.dumpId)` (v\(oldManifest.version))",
            "- **Target (New)**: `\(newManifest.dumpId)` (v\(newManifest.version))",
            "- **Generated**: `\(iso.string(from: createdAt))`", "",
            "## Summary",
            "| Category | Added | Removed | Modified |", "| --- | ---: | ---: | ---: |",
            "| Objective-C Classes | +\(addedObjC.count) | -\(removedObjC.count) | ~\(modifiedObjC.count) |",
            "| Swift Types | +\(addedSwift.count) | -\(removedSwift.count) | — |",
            "| Symbols | +\(totalAddedSyms) | -\(totalRemovedSyms) | — |",
            "| Strings | +\(totalAddedStrs) | -\(totalRemovedStrs) | — |",
            "| Entitlements | +\(addedEnts.count) | -\(removedEnts.count) | — |",
            "| Linked Dylibs | +\(addedDylibs.count) | -\(removedDylibs.count) | — |",
            "| Info.plist Keys | — | — | ~\(plistChanges.count) |",
            "| Segment Size Deltas | — | — | ~\(segDeltas.count) |", ""
        ]

        func appendList(_ title: String, _ items: [String], cap: Int = 200) {
            guard !items.isEmpty else { return }
            lines.append("## \(title) (\(items.count))")
            for item in items.prefix(cap) { lines.append("- `\(item)`") }
            if items.count > cap { lines.append("- _… and \(items.count - cap) more_") }
            lines.append("")
        }

        func appendPair(_ title: String, added: [String], removed: [String], cap: Int = 200) {
            guard !added.isEmpty || !removed.isEmpty else { return }
            lines.append("## \(title)")
            if !added.isEmpty {
                lines.append("### Added (\(added.count))")
                for i in added.prefix(cap) { lines.append("- `+ \(i)`") }
                if added.count > cap { lines.append("- _… and \(added.count - cap) more_") }
            }
            if !removed.isEmpty {
                lines.append("### Removed (\(removed.count))")
                for i in removed.prefix(cap) { lines.append("- `- \(i)`") }
                if removed.count > cap { lines.append("- _… and \(removed.count - cap) more_") }
            }
            lines.append("")
        }

        appendList("Info.plist Changes", plistChanges)
        appendList("Segment Size Deltas", segDeltas)
        appendPair("Entitlements", added: addedEnts, removed: removedEnts)
        appendPair("Linked Dylibs", added: addedDylibs, removed: removedDylibs)
        appendPair("Objective-C Classes", added: addedObjC, removed: removedObjC)

        if !modifiedObjC.isEmpty || truncatedObjCHeaderPairs > 0 {
            lines.append("## Modified Objective-C Classes (\(modifiedObjC.count))")
            if truncatedObjCHeaderPairs > 0 {
                lines.append("_Note: Method-level header inspection was capped at \(maxInspectedHeaderPairs) shared Objective-C classes (\(truncatedObjCHeaderPairs) additional class header pair(s) skipped)._")
            }
            for cls in modifiedObjC.prefix(100) {
                lines.append("### `\(cls.className)` (+\(cls.addedMethods.count) / -\(cls.removedMethods.count))")
                for m in cls.addedMethods.prefix(25) { lines.append("- `+ \(m)`") }
                for m in cls.removedMethods.prefix(25) { lines.append("- `- \(m)`") }
            }
            if modifiedObjC.count > 100 { lines.append("- _… and \(modifiedObjC.count - 100) more modified classes_") }
            lines.append("")
        }

        appendPair("Swift Types", added: addedSwift, removed: removedSwift)
        appendPair("Symbols", added: addedSyms, removed: removedSyms, cap: 150)
        appendPair("Strings", added: addedStrs, removed: removedStrs, cap: 150)
        return lines.joined(separator: "\n")
    }
}
