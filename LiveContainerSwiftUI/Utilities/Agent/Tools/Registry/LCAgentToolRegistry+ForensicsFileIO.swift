//
//  LCAgentToolRegistry+ForensicsFileIO.swift
//  LiveContainerSwiftUI
//
//  Sandboxed app file listing, file reading, plist decoding, and Mach-O/binary header inspection.
//

import Foundation

extension LCAgentToolRegistry {
    @MainActor
    static func executeAppListFiles(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let resolved: ResolvedAppInspectionRoot
        switch await resolveAppInspectionRoot(args: args) {
        case .resolved(let root):
            resolved = root
        case .failure(let err):
            return err
        }
        defer { resolved.stopAccess() }

        let rootURL = resolved.rootURL
        let displayName = resolved.displayName
        let bundleId = resolved.bundleId
        let scope = resolved.scope
        let scopeLabel = resolved.scopeLabel
        let subPath = args["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let maxResults = min(max(1, args["max_results"]?.intValue ?? 120), 300)

        return await Task.detached(priority: .userInitiated) {
            do {
                let targetDir = try Self.resolveSafeAppContainerPath(
                    rootURL: rootURL,
                    relativePath: subPath,
                    allowEmpty: true
                )
                if scope == "documents" || scope == "app_group" {
                    try await LCAgentBinaryPatchTools.requireUnlockedIfPathInsideInstalledApp(targetDir)
                }
                let fm = FileManager.default
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: targetDir.path, isDirectory: &isDir) else {
                    return LCAgentToolExecutionOutcome(
                        content: "Directory not found in \(scopeLabel): '\(subPath)'.",
                        isError: true
                    )
                }
                guard isDir.boolValue else {
                    return LCAgentToolExecutionOutcome(
                        content: "'\(subPath)' is a file, not a directory. Use app_read_file instead.",
                        isError: true
                    )
                }

                let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
                let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

                // Breadth-first traversal sorted alphabetically per directory so top-level files
                // (Info.plist, executable, Frameworks/, PlugIns/, Documents/, Library/Preferences/)
                // always appear first even in large bundles.
                var queue: [URL] = [targetDir]
                var queueIndex = 0
                var entries: [String] = []
                entries.reserveCapacity(maxResults)
                var hasMore = false

                while queueIndex < queue.count && entries.count < maxResults {
                    let currentDir = queue[queueIndex]
                    queueIndex += 1

                    guard let children = try? fm.contentsOfDirectory(
                        at: currentDir,
                        includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                        options: []
                    ) else {
                        continue
                    }

                    let sortedChildren = children.sorted {
                        $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
                    }

                    for child in sortedChildren {
                        guard let vals = try? child.resourceValues(
                            forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
                        ) else {
                            continue
                        }
                        if vals.isSymbolicLink == true {
                            continue
                        }
                        let canonicalChild = child.resolvingSymlinksInPath().standardizedFileURL.path
                        guard canonicalChild.hasPrefix(rootPrefix) else {
                            continue
                        }
                        let relPath = String(canonicalChild.dropFirst(rootPrefix.count))
                        guard !relPath.isEmpty else { continue }

                        if entries.count >= maxResults {
                            hasMore = true
                            break
                        }

                        if vals.isDirectory == true {
                            entries.append("[DIR] \(relPath)/")
                            queue.append(child)
                        } else {
                            let sizeBytes = Int64(vals.fileSize ?? 0)
                            let sizeText = ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
                            entries.append("\(relPath) (\(sizeText))")
                        }
                    }
                }

                if queueIndex < queue.count {
                    hasMore = true
                }

                let scopeHeader = subPath.isEmpty ? scopeLabel : "\(scopeLabel) under '\(subPath)'"
                if entries.isEmpty {
                    return LCAgentToolExecutionOutcome(
                        content: "No files found in '\(displayName)' (\(bundleId)) \(scopeHeader)."
                    )
                }

                var lines: [String] = [
                    "Files in '\(displayName)' (\(bundleId)) [\(scopeHeader)] (\(entries.count) shown\(hasMore ? ", more available" : "")):"
                ]
                lines.append(contentsOf: entries)
                if hasMore {
                    lines.append("… (capped at \(maxResults) entries; pass a narrower 'path' subdirectory or raise 'max_results' up to 300)")
                }
                return LCAgentToolExecutionOutcome(content: Self.truncateOutput(lines.joined(separator: "\n")))
            } catch {
                return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
            }
        }.value
    }

    @MainActor
    static func executeAppReadFile(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let relPath = args["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !relPath.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'path'.", isError: true)
        }
        let requestedHexOffset = args["hex_offset"]?.intValue
        let requestedHexLength = args["hex_length"]?.intValue
        if let requestedHexOffset, requestedHexOffset < 0 {
            return LCAgentToolExecutionOutcome(content: "hex_offset must be non-negative.", isError: true)
        }
        let isHexMode = (requestedHexOffset != nil || requestedHexLength != nil)

        let resolved: ResolvedAppInspectionRoot
        switch await resolveAppInspectionRoot(args: args) {
        case .resolved(let root):
            resolved = root
        case .failure(let err):
            return err
        }
        defer { resolved.stopAccess() }

        let rootURL = resolved.rootURL
        let displayName = resolved.displayName
        let bundleId = resolved.bundleId
        let scope = resolved.scope
        let scopeLabel = resolved.scopeLabel
        let startLine = max(1, args["start_line"]?.intValue ?? 1)
        let lineCount = min(max(1, args["line_count"]?.intValue ?? args["max_lines"]?.intValue ?? 150), 300)

        return await Task.detached(priority: .userInitiated) {
            do {
                let fileURL = try Self.resolveSafeAppContainerPath(
                    rootURL: rootURL,
                    relativePath: relPath,
                    allowEmpty: false
                )
                if Self.isHostInspectionScope(scope), Self.isBlockedCredentialFile(at: fileURL) {
                    return LCAgentToolExecutionOutcome(
                        content: "Refusing to read signing credential file '\(relPath)' in scope '\(scope)'.",
                        isError: true
                    )
                }
                if scope == "documents" || scope == "app_group" {
                    try await LCAgentBinaryPatchTools.requireUnlockedIfPathInsideInstalledApp(fileURL)
                }
                let fm = FileManager.default
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: fileURL.path, isDirectory: &isDir) else {
                    return LCAgentToolExecutionOutcome(
                        content: "File not found in \(scopeLabel): '\(relPath)'.",
                        isError: true
                    )
                }
                guard !isDir.boolValue else {
                    return LCAgentToolExecutionOutcome(
                        content: "'\(relPath)' is a directory, not a file. Use app_list_files with path='\(relPath)' instead.",
                        isError: true
                    )
                }

                if isHexMode {
                    let offsetVal = UInt64(max(0, requestedHexOffset ?? 0))
                    let lengthVal = min(max(1, requestedHexLength ?? 512), 4096)
                    let page = try LCFileExplorerService.loadHexPage(
                        at: fileURL,
                        rootURL: rootURL,
                        needsSecurityScope: false,
                        offset: offsetVal,
                        pageSize: lengthVal
                    )
                    let dump = LCFileExplorerService.formatHexDump(data: page.data, baseOffset: page.offset)
                    let endOffset = page.offset + UInt64(page.data.count)
                    let remaining = page.fileSize > endOffset ? page.fileSize - endOffset : 0
                    let nextHint = remaining > 0
                        ? "\n… (\(remaining) byte(s) remaining; pass hex_offset=\(endOffset))"
                        : ""
                    let header = "Hex dump of '\(relPath)' in \(scopeLabel) (offset=\(page.offset) [0x\(String(page.offset, radix: 16))], bytes=\(page.data.count), fileSize=\(page.fileSize)):"
                    let scrubbed = LCAgentKeychain.scrubSecrets(from: dump)
                    return LCAgentToolExecutionOutcome(
                        content: Self.truncateUTF8Bytes("\(header)\n\(scrubbed)\(nextHint)", maxBytes: 24 * 1024, label: "24 KB")
                    )
                }

                let attrs = try fm.attributesOfItem(atPath: fileURL.path)
                let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let sizeText = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)

                // Sniff the first 64 bytes before loading full file contents into memory.
                let headerBytes: Data
                if fileSize > 0 {
                    let handle = try FileHandle(forReadingFrom: fileURL)
                    defer { try? handle.close() }
                    headerBytes = (try? handle.read(upToCount: 64)) ?? Data()
                } else {
                    headerBytes = Data()
                }

                let dumpHint = Self.isHostInspectionScope(scope)
                    ? "Pass hex_offset/hex_length for a hex dump, or run `binary_inspect_macho` / `dump_create_from_app` with `source_path`."
                    : "Run `dump_create_from_app` with bundle_id=\"\(bundleId)\" (set profile=\"full_bundle\" if inspecting an embedded .framework/.dylib) for full static Mach-O extraction, or pass hex_offset/hex_length for a hex dump."

                if let machODesc = Self.describeMachOHeader(headerBytes) {
                    return LCAgentToolExecutionOutcome(
                        content: """
                        Binary file '\(relPath)' in '\(displayName)' (\(bundleId)) [\(scope)]:
                        - format: \(machODesc)
                        - size: \(sizeText) (\(fileSize) bytes)
                        - next step: \(dumpHint)
                        """
                    )
                }

                let maxInspectBytes: Int64 = 4 * 1024 * 1024
                if fileSize > maxInspectBytes {
                    let formatHint = Self.describeCommonBinaryHeader(headerBytes) ?? "large file"
                    return LCAgentToolExecutionOutcome(
                        content: """
                        File '\(relPath)' is \(sizeText) (\(fileSize) bytes, \(formatHint)), exceeding the 4 MB direct read limit.
                        \(dumpHint)
                        """
                    )
                }

                let data = try Data(contentsOf: fileURL)
                let fileExt = fileURL.pathExtension.lowercased()

                var decodedText: String? = nil
                var formatNote = ""

                // 1. Smart Binary Plist & .mobileprovision decoding
                if let plistDecoded = Self.decodePlistToXMLText(data: data, fileExtension: fileExt) {
                    decodedText = plistDecoded.text
                    formatNote = plistDecoded.note
                } else if let utf8 = String(data: data, encoding: .utf8), !utf8.contains("\0") {
                    decodedText = utf8
                } else if (fileExt == "strings" || data.starts(with: Data([0xFF, 0xFE])) || data.starts(with: Data([0xFE, 0xFF]))),
                          let utf16 = String(data: data, encoding: .utf16),
                          !utf16.contains("\0") {
                    decodedText = utf16
                    formatNote = " [UTF-16 text]"
                }

                guard let rawText = decodedText else {
                    let hint = Self.describeCommonBinaryHeader(headerBytes) ?? "binary data"
                    return LCAgentToolExecutionOutcome(
                        content: """
                        Binary file '\(relPath)' in '\(displayName)' (\(bundleId)) [\(scope)]:
                        - format: \(hint)
                        - size: \(sizeText) (\(fileSize) bytes)
                        - hint: Cannot display raw binary bytes as UTF-8 text. \(dumpHint)
                        """
                    )
                }

                let scrubbed = LCAgentKeychain.scrubSecrets(from: rawText)
                let allLines = scrubbed
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map(String.init)
                let totalLines = allLines.count

                if startLine > totalLines {
                    return LCAgentToolExecutionOutcome(
                        content: "File '\(relPath)' has only \(totalLines) line(s); start_line \(startLine) is past EOF."
                    )
                }

                let endLine = min(totalLines, startLine + lineCount - 1)
                var rendered: [String] = [
                    "App '\(displayName)' (\(bundleId)) [\(scope)] \(relPath)\(formatNote) (lines \(startLine)-\(endLine) of \(totalLines), \(sizeText)):"
                ]
                rendered.reserveCapacity(endLine - startLine + 3)
                for lineNo in startLine...endLine {
                    rendered.append(String(format: "%4d | %@", lineNo, allLines[lineNo - 1]))
                }
                if endLine < totalLines {
                    rendered.append("… (\(totalLines - endLine) more line(s) remaining; call app_read_file with start_line=\(endLine + 1))")
                }

                let maxAppReadBytes = 16 * 1024
                return LCAgentToolExecutionOutcome(
                    content: Self.truncateUTF8Bytes(rendered.joined(separator: "\n"), maxBytes: maxAppReadBytes, label: "16 KB")
                )
            } catch {
                return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
            }
        }.value
    }

    private static func decodePlistToXMLText(data: Data, fileExtension: String) -> (text: String, note: String)? {
        let ext = fileExtension.lowercased()
        let isBinaryPlistHeader = data.count >= 6 && data.starts(with: Data("bplist".utf8))

        if ext == "mobileprovision" {
            let startMarkers = [Data("<?xml".utf8), Data("<plist".utf8)]
            let endMarker = Data("</plist>".utf8)
            for marker in startMarkers {
                if let startRange = data.range(of: marker),
                   let endRange = data.range(of: endMarker, in: startRange.lowerBound..<data.endIndex) {
                    let xmlSlice = Data(data[startRange.lowerBound..<endRange.upperBound])
                    var format = PropertyListSerialization.PropertyListFormat.xml
                    if let obj = try? PropertyListSerialization.propertyList(
                        from: xmlSlice,
                        options: [],
                        format: &format
                    ),
                       let prettyData = try? PropertyListSerialization.data(
                        fromPropertyList: obj,
                        format: .xml,
                        options: 0
                       ),
                       let prettyText = String(data: prettyData, encoding: .utf8) {
                        return (prettyText, " [decoded .mobileprovision plist]")
                    }
                    if let rawXML = String(data: xmlSlice, encoding: .utf8) {
                        return (rawXML, " [extracted .mobileprovision XML]")
                    }
                }
            }
            return nil
        }

        guard isBinaryPlistHeader || ext == "plist" || ext == "strings" else {
            return nil
        }

        var format = PropertyListSerialization.PropertyListFormat.xml
        guard let plistObj = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: &format
        ) else {
            return nil
        }

        if format == .binary || isBinaryPlistHeader {
            if let xmlData = try? PropertyListSerialization.data(
                fromPropertyList: plistObj,
                format: .xml,
                options: 0
            ),
               let xmlText = String(data: xmlData, encoding: .utf8) {
                return (xmlText, " [decoded from binary plist]")
            }
        }
        return nil
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, data.count >= offset + 4 else { return nil }
        let base = data.startIndex + offset
        return (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, data.count >= offset + 4 else { return nil }
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    private static func machOCPUName(cpuType: UInt32, cpuSubtype: UInt32) -> String {
        switch cpuType {
        case 0x0100_000C:
            return (cpuSubtype & 0x00FF_FFFF) == 2 ? "arm64e" : "arm64"
        case 0x0200_000C:
            return "arm64_32"
        case 0x0000_000C:
            return "arm (32-bit)"
        case 0x0100_0007:
            return "x86_64"
        case 0x0000_0007:
            return "i386"
        default:
            return String(format: "cpuType=0x%X", cpuType)
        }
    }

    private static func describeMachOHeader(_ header: Data) -> String? {
        guard let magicBE = readUInt32BE(header, at: 0) else { return nil }
        switch magicBE {
        case 0xCFFA_EDFE:
            let cpu = readUInt32LE(header, at: 4) ?? 0
            let sub = readUInt32LE(header, at: 8) ?? 0
            return "Mach-O 64-bit little-endian (\(machOCPUName(cpuType: cpu, cpuSubtype: sub)), magic=0xFEEDFACF)"
        case 0xFEED_FACF:
            let cpu = readUInt32BE(header, at: 4) ?? 0
            let sub = readUInt32BE(header, at: 8) ?? 0
            return "Mach-O 64-bit big-endian (\(machOCPUName(cpuType: cpu, cpuSubtype: sub)), magic=0xFEEDFACF)"
        case 0xCEFA_EDFE:
            let cpu = readUInt32LE(header, at: 4) ?? 0
            let sub = readUInt32LE(header, at: 8) ?? 0
            return "Mach-O 32-bit little-endian (\(machOCPUName(cpuType: cpu, cpuSubtype: sub)), magic=0xFEEDFACE)"
        case 0xFEED_FACE:
            let cpu = readUInt32BE(header, at: 4) ?? 0
            let sub = readUInt32BE(header, at: 8) ?? 0
            return "Mach-O 32-bit big-endian (\(machOCPUName(cpuType: cpu, cpuSubtype: sub)), magic=0xFEEDFACE)"
        case 0xCAFE_BABE:
            if let nfat = readUInt32BE(header, at: 4), (1...20).contains(nfat) {
                return "Universal/Fat Mach-O (\(nfat) slice(s), magic=0xCAFEBABE)"
            }
            return nil
        case 0xBEBA_FECA:
            if let nfat = readUInt32LE(header, at: 4), (1...20).contains(nfat) {
                return "Universal/Fat Mach-O (\(nfat) slice(s), magic=0xBEBAFECA)"
            }
            return nil
        case 0xCAFE_BABF, 0xBFBA_FECA:
            return "Universal/Fat Mach-O 64-bit"
        default:
            return nil
        }
    }

    private static func describeCommonBinaryHeader(_ header: Data) -> String? {
        if header.starts(with: Data([0x89, 0x50, 0x4E, 0x47])) { return "PNG image" }
        if header.starts(with: Data([0xFF, 0xD8, 0xFF])) { return "JPEG image" }
        if header.starts(with: Data("SQLite format 3\0".utf8)) { return "SQLite 3 database" }
        if header.starts(with: Data("PK\u{03}\u{04}".utf8)) { return "ZIP archive" }
        if header.starts(with: Data("%PDF-".utf8)) { return "PDF document" }
        if header.starts(with: Data("BOMStore".utf8)) { return "Apple Compiled Asset Catalog (Assets.car / BOMStore)" }
        if header.starts(with: Data("bplist".utf8)) { return "Binary Property List" }
        return nil
    }
}
