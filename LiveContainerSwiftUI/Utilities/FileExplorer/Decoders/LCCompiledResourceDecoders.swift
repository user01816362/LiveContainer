//
//  LCCompiledResourceDecoders.swift
//  LiveContainerSwiftUI
//
//  Pure-Swift, read-only, bounds-checked decoders for compiled Apple resource
//  artifacts: Assets.car (BOMStore / CoreUI), compiled .nib (NIBArchive),
//  Zstandard (.zst), and Debian (.deb) archives.
//

import Foundation

/// Inspects compiled resource files (`Assets.car`, `.nib`, `.zst`, `.deb`) using
/// strictly bounded `pread(2)` reads without external dependencies.
enum LCCompiledResourceDecoders {
    private static let maxNIBReadBytes = 4 * 1024 * 1024
    private static let maxBOMTableBytes = 8 * 1024 * 1024
    private static let maxBOMVarsBytes = 1 * 1024 * 1024

    private static let carKeyTokens: [UInt32: String] = [
        1: "Element", 2: "Part", 3: "Size", 4: "Direction", 6: "Value", 7: "Appearance",
        8: "Dimension1", 9: "Dimension2", 10: "State", 12: "Scale", 14: "Gamut",
        15: "Idiom", 16: "Subtype", 17: "Identifier", 18: "PreviousValue", 19: "PreviousState",
        20: "SizeClassH", 21: "SizeClassV", 22: "MemoryClass", 23: "GraphicsClass",
        24: "Localization", 25: "GlyphWeight", 26: "GlyphSize"
    ]

    /// Inspects a compiled resource file at `url` and returns a structured forensic
    /// report if the file matches a supported binary resource format.
    static func inspectCompiledResource(at url: URL, maxItems: Int = 200) -> LCResourceInspectionReport? {
        guard let reader = try? LCBoundedFileReader(url: url),
              reader.fileSize >= 4,
              let head = try? reader.readUpTo(offset: 0, maxCount: 64) else {
            return nil
        }

        let limit = max(1, min(maxItems, 1000))
        if head.count >= 32, head.starts(with: Data("BOMStore".utf8)) {
            return parseBOMStore(reader: reader, header: head, maxItems: limit)
        }
        if head.count >= 50, head.starts(with: Data("NIBArchive".utf8)) {
            return parseNIBArchive(reader: reader, maxItems: limit)
        }
        if url.pathExtension.lowercased() == "nib", head.count >= 8, head.starts(with: Data("bplist00".utf8)) {
            return parseKeyedPlistNIB(reader: reader, maxItems: limit)
        }
        if let magic = head.lcReadUInt32(at: 0).map(UInt32.init(littleEndian:)), magic == 0xFD2F_B528 {
            return parseZstdFrame(reader: reader, header: head)
        }
        if head.count >= 8, head.starts(with: Data("!<arch>\n".utf8)) {
            return parseDebArchive(reader: reader, maxItems: limit)
        }
        return nil
    }

    // MARK: - Assets.car (BOMStore)

    private struct BOMBlockTable {
        let data: Data
        let count: Int

        func readBlock(index: Int, reader: LCBoundedFileReader, maxLength: Int) -> Data? {
            guard index >= 0, index < count else { return nil }
            let off = 4 + index * 8
            guard let addr = data.lcReadUInt32(at: off).map(UInt32.init(bigEndian:)),
                  let len = data.lcReadUInt32(at: off + 4).map(UInt32.init(bigEndian:)),
                  addr > 0, len > 0 else { return nil }
            let (end, overflow) = UInt64(addr).addingReportingOverflow(UInt64(len))
            guard !overflow, end <= reader.fileSize else { return nil }
            return try? reader.readData(offset: UInt64(addr), count: min(Int(len), maxLength))
        }
    }

    private static func parseBOMStore(
        reader: LCBoundedFileReader,
        header: Data,
        maxItems: Int
    ) -> LCResourceInspectionReport? {
        guard let version = header.lcReadUInt32(at: 8).map(UInt32.init(bigEndian:)),
              let numberOfBlocks = header.lcReadUInt32(at: 12).map(UInt32.init(bigEndian:)),
              let indexOffset = header.lcReadUInt32(at: 16).map(UInt32.init(bigEndian:)),
              let indexLength = header.lcReadUInt32(at: 20).map(UInt32.init(bigEndian:)),
              let varsOffset = header.lcReadUInt32(at: 24).map(UInt32.init(bigEndian:)),
              let varsLength = header.lcReadUInt32(at: 28).map(UInt32.init(bigEndian:)),
              indexLength >= 4, Int(indexLength) <= maxBOMTableBytes,
              varsLength >= 4, Int(varsLength) <= maxBOMVarsBytes,
              let tableData = try? reader.readData(offset: UInt64(indexOffset), count: Int(indexLength)),
              let rawBlockCount = tableData.lcReadUInt32(at: 0).map(UInt32.init(bigEndian:)),
              let varsData = try? reader.readData(offset: UInt64(varsOffset), count: Int(varsLength)) else {
            return nil
        }

        let blocks = BOMBlockTable(data: tableData, count: min(Int(rawBlockCount), (tableData.count - 4) / 8))
        let vars = parseBOMVariables(varsData)
        var metadata: [String: String] = [
            "BOM Version": "\(version)",
            "Blocks": "\(numberOfBlocks)",
            "Variables": vars.keys.sorted().joined(separator: ", "),
            "File Size": "\(reader.fileSize) B"
        ]

        var headerRenditionCount: UInt32?
        if let carIdx = vars["CARHEADER"],
           let car = blocks.readBlock(index: carIdx, reader: reader, maxLength: 512), car.count >= 20 {
            let coreVer = car.lcReadUInt32(at: 4).map(UInt32.init(littleEndian:)) ?? 0
            let storVer = car.lcReadUInt32(at: 8).map(UInt32.init(littleEndian:)) ?? 0
            let rCount = car.lcReadUInt32(at: 16).map(UInt32.init(littleEndian:)) ?? 0
            headerRenditionCount = rCount
            metadata["CoreUI Version"] = "\(coreVer)"
            metadata["Storage Version"] = "\(storVer)"
            metadata["Declared Renditions"] = "\(rCount)"
            if car.count >= 148 {
                let mainVer = car.lcReadCString(at: 20, maxLength: 128).trimmingCharacters(in: .whitespacesAndNewlines)
                if !mainVer.isEmpty { metadata["CoreUI Build"] = mainVer }
            }
            if car.count >= 404 {
                let toolVer = car.lcReadCString(at: 148, maxLength: 256).trimmingCharacters(in: .whitespacesAndNewlines)
                if !toolVer.isEmpty { metadata["Authoring Tool"] = toolVer }
            }
            if car.count >= 428, let schemaVer = car.lcReadUInt32(at: 424).map(UInt32.init(littleEndian:)) {
                metadata["Schema Version"] = "\(schemaVer)"
            }
        }

        if let kfIdx = vars["KEYFORMAT"],
           let kf = blocks.readBlock(index: kfIdx, reader: reader, maxLength: 256), kf.count >= 12 {
            let tokenCount = min(Int(kf.lcReadUInt32(at: 8).map(UInt32.init(littleEndian:)) ?? 0), 32)
            let tokens = (0..<tokenCount).compactMap { i -> String? in
                kf.lcReadUInt32(at: 12 + i * 4).map { carKeyTokens[UInt32(littleEndian: $0)] ?? "Attr(\(UInt32(littleEndian: $0)))" }
            }
            if !tokens.isEmpty { metadata["Key Format"] = tokens.joined(separator: ", ") }
        }

        if let appIdx = vars["APPEARANCEKEYS"] {
            var appearances: [String] = []
            _ = walkBOMTree(rootBlockIndex: appIdx, blocks: blocks, reader: reader, maxLeaves: 32) { keyIdx, _ in
                if let d = blocks.readBlock(index: keyIdx, reader: reader, maxLength: 128) {
                    let s = d.lcReadCString(at: 0, maxLength: 128)
                    if !s.isEmpty { appearances.append(s) }
                }
            }
            if !appearances.isEmpty { metadata["Appearances"] = appearances.joined(separator: ", ") }
        }

        var assetNames: [String] = []
        var facetTotal: UInt32 = 0
        if let facetIdx = vars["FACETKEYS"] {
            facetTotal = walkBOMTree(rootBlockIndex: facetIdx, blocks: blocks, reader: reader, maxLeaves: maxItems) { keyIdx, _ in
                if let d = blocks.readBlock(index: keyIdx, reader: reader, maxLength: 256) {
                    let raw = String(decoding: d, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                    if !raw.isEmpty { assetNames.append(raw) }
                }
            }
            metadata["Asset Facets"] = "\(facetTotal)"
        }

        var renditionTotal: UInt32 = headerRenditionCount ?? 0
        var imageCount = 0, colorCount = 0, vectorOrDataCount = 0
        var extraNames: [String] = []
        if let rendIdx = vars["RENDITIONS"] {
            let treeCount = walkBOMTree(rootBlockIndex: rendIdx, blocks: blocks, reader: reader, maxLeaves: min(max(maxItems, 200), 400)) { _, valIdx in
                guard let csi = blocks.readBlock(index: valIdx, reader: reader, maxLength: 168),
                      csi.count >= 40, csi.starts(with: Data("ISTC".utf8)) else { return }
                let width = csi.lcReadUInt32(at: 12).map(UInt32.init(littleEndian:)) ?? 0
                let pixelFmt = String(decoding: csi[csi.startIndex + 24 ..< csi.startIndex + 28], as: UTF8.self)
                let layout = csi.lcReadUInt16(at: 36).map(UInt16.init(littleEndian:)) ?? 0
                if layout == 1009 { colorCount += 1 }
                else if layout == 1000 || layout == 1004 || layout == 1017 || pixelFmt == "ATAD" || pixelFmt == " FDP" || pixelFmt == " GVS" {
                    vectorOrDataCount += 1
                } else if width > 0 || layout <= 100 { imageCount += 1 }
                else { vectorOrDataCount += 1 }
                if assetNames.isEmpty && extraNames.count < maxItems && csi.count > 40 {
                    let name = csi.lcReadCString(at: 40, maxLength: 128)
                    if !name.isEmpty { extraNames.append(name) }
                }
            }
            if treeCount > 0 { renditionTotal = treeCount }
        }

        metadata["Renditions"] = "\(renditionTotal)"
        metadata["Sampled Images"] = "\(imageCount)"
        metadata["Sampled Colors"] = "\(colorCount)"
        metadata["Sampled Vector/Data"] = "\(vectorOrDataCount)"
        let items = Array((assetNames.isEmpty ? extraNames : assetNames).prefix(maxItems))
        let summary = "Assets.car: \(facetTotal) assets, \(renditionTotal) renditions (sampled: \(imageCount) images, \(colorCount) colors, \(vectorOrDataCount) vector/data)"
        return LCResourceInspectionReport(format: "Asset Catalog (Assets.car)", summary: summary, metadata: metadata, items: items)
    }

    private static func parseBOMVariables(_ data: Data) -> [String: Int] {
        guard let rawCount = data.lcReadUInt32(at: 0).map(UInt32.init(bigEndian:)) else { return [:] }
        var vars: [String: Int] = [:]
        var offset = 4
        for _ in 0..<min(Int(rawCount), 512) {
            guard offset + 5 <= data.count,
                  let blockIdx = data.lcReadUInt32(at: offset).map(UInt32.init(bigEndian:)) else { break }
            let nameLen = Int(data[data.startIndex + offset + 4])
            offset += 5
            guard offset + nameLen <= data.count else { break }
            let name = String(decoding: data[data.startIndex + offset ..< data.startIndex + offset + nameLen], as: UTF8.self)
            offset += nameLen
            if !name.isEmpty { vars[name] = Int(blockIdx) }
        }
        return vars
    }

    private static func walkBOMTree(
        rootBlockIndex: Int,
        blocks: BOMBlockTable,
        reader: LCBoundedFileReader,
        maxLeaves: Int,
        visit: (Int, Int) -> Void
    ) -> UInt32 {
        guard let tree = blocks.readBlock(index: rootBlockIndex, reader: reader, maxLength: 32),
              tree.count >= 20, tree.starts(with: Data("tree".utf8)),
              let childIdx = tree.lcReadUInt32(at: 8).map(UInt32.init(bigEndian:)),
              let pathCount = tree.lcReadUInt32(at: 16).map(UInt32.init(bigEndian:)) else { return 0 }

        var currentIdx = Int(childIdx)
        var seen = Set<Int>()
        for _ in 0..<16 {
            guard !seen.contains(currentIdx),
                  let node = blocks.readBlock(index: currentIdx, reader: reader, maxLength: 65_536),
                  node.count >= 12,
                  let isLeaf = node.lcReadUInt16(at: 0).map(UInt16.init(bigEndian:)),
                  let count = node.lcReadUInt16(at: 2).map(UInt16.init(bigEndian:)) else { return pathCount }
            seen.insert(currentIdx)
            if isLeaf != 0 { break }
            guard count > 0, node.count >= 20,
                  let next = node.lcReadUInt32(at: 12).map(UInt32.init(bigEndian:)) else { return pathCount }
            currentIdx = Int(next)
        }

        var emitted = 0
        var visitedLeaves = Set<Int>()
        while currentIdx > 0, emitted < maxLeaves, visitedLeaves.count < 2048, !visitedLeaves.contains(currentIdx) {
            visitedLeaves.insert(currentIdx)
            guard let leaf = blocks.readBlock(index: currentIdx, reader: reader, maxLength: 131_072),
                  leaf.count >= 12,
                  leaf.lcReadUInt16(at: 0).map(UInt16.init(bigEndian:)) != 0,
                  let count = leaf.lcReadUInt16(at: 2).map(UInt16.init(bigEndian:)),
                  let forward = leaf.lcReadUInt32(at: 4).map(UInt32.init(bigEndian:)) else { break }
            for i in 0..<min(Int(count), (leaf.count - 12) / 8) where emitted < maxLeaves {
                let off = 12 + i * 8
                guard let valIdx = leaf.lcReadUInt32(at: off).map(UInt32.init(bigEndian:)),
                      let keyIdx = leaf.lcReadUInt32(at: off + 4).map(UInt32.init(bigEndian:)) else { break }
                visit(Int(keyIdx), Int(valIdx))
                emitted += 1
            }
            currentIdx = Int(forward)
        }
        return pathCount
    }

    // MARK: - Compiled .nib (NIBArchive & Keyed Plist NIB)

    private static func parseNIBArchive(reader: LCBoundedFileReader, maxItems: Int) -> LCResourceInspectionReport? {
        guard reader.fileSize <= UInt64(maxNIBReadBytes),
              let data = try? reader.readData(offset: 0, count: Int(reader.fileSize)),
              data.count >= 50 else { return nil }

        let u32: (Int) -> Int = { Int(data.lcReadUInt32(at: $0).map(UInt32.init(littleEndian:)) ?? 0) }
        let ver1 = u32(10), ver2 = u32(14), objCount = u32(18)
        let keyCount = u32(26), keyOffset = u32(30)
        let valCount = u32(34), valOffset = u32(38)
        let clsCount = u32(42), clsOffset = u32(46)

        var classNames: [String] = []
        var pos = clsOffset
        for _ in 0..<min(clsCount, 2000) {
            guard pos >= 0, pos < data.count,
                  let (nameLen, p1) = readNibVarint(data, offset: pos),
                  let (extraCount, p2) = readNibVarint(data, offset: p1) else { break }
            let (extraBytes, ov1) = extraCount.multipliedReportingOverflow(by: 4)
            guard !ov1, extraBytes <= UInt64(data.count) else { break }
            let (nameStart, ov2) = p2.addingReportingOverflow(Int(extraBytes))
            guard !ov2, nameStart <= data.count, nameLen <= UInt64(data.count - nameStart) else { break }
            let raw = data[data.startIndex + nameStart ..< data.startIndex + nameStart + Int(nameLen)]
            let name = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
            if !name.isEmpty { classNames.append(name) }
            pos = nameStart + Int(nameLen)
        }

        var keys: [String] = []
        pos = keyOffset
        for _ in 0..<min(keyCount, 4000) {
            guard pos >= 0, pos < data.count,
                  let (kLen, p1) = readNibVarint(data, offset: pos),
                  kLen <= UInt64(data.count - p1) else { break }
            keys.append(String(decoding: data[data.startIndex + p1 ..< data.startIndex + p1 + Int(kLen)], as: UTF8.self))
            pos = p1 + Int(kLen)
        }

        var stringValues: [String] = []
        pos = valOffset
        for _ in 0..<min(valCount, 4000) {
            guard pos >= 0, pos < data.count,
                  let (keyIdx, p1) = readNibVarint(data, offset: pos), p1 < data.count else { break }
            let valueType = data[data.startIndex + p1]
            pos = p1 + 1
            switch valueType {
            case 0: pos += 1
            case 1: pos += 2
            case 2, 6, 10: pos += 4
            case 3, 7: pos += 8
            case 4, 5, 9: break
            case 8:
                guard let (len, p2) = readNibVarint(data, offset: pos), len <= UInt64(data.count - p2) else {
                    pos = data.count; break
                }
                let slice = data[data.startIndex + p2 ..< data.startIndex + p2 + Int(len)]
                if len > 0, len <= 512, !slice.contains(0), let s = String(data: slice, encoding: .utf8),
                   s.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) {
                    let keyName = keyIdx < UInt64(keys.count) ? keys[Int(keyIdx)] : "key#\(keyIdx)"
                    stringValues.append("\(keyName) = \"\(s)\"")
                }
                pos = p2 + Int(len)
            default: pos = data.count
            }
        }

        var items: [String] = classNames.prefix(maxItems / 2).map { "class \($0)" }
        for val in stringValues where items.count < maxItems { items.append("str \(val)") }
        for key in keys where items.count < maxItems { items.append("key \(key)") }
        return LCResourceInspectionReport(
            format: "Compiled NIB (NIBArchive)",
            summary: "NIBArchive: \(clsCount) classes, \(objCount) objects, \(keyCount) keys, \(valCount) values",
            metadata: ["Format Version": "\(ver1).\(ver2)", "Objects": "\(objCount)", "Classes": "\(clsCount)", "Keys": "\(keyCount)", "Values": "\(valCount)", "File Size": "\(reader.fileSize) B"],
            items: items
        )
    }

    private static func readNibVarint(_ data: Data, offset: Int) -> (UInt64, Int)? {
        var result: UInt64 = 0, shift: UInt64 = 0, idx = offset
        while idx < data.count && shift < 64 {
            let b = data[data.startIndex + idx]; idx += 1
            result |= UInt64(b & 0x7F) << shift
            if (b & 0x80) != 0 { return (result, idx) }
            shift += 7
        }
        return nil
    }

    private static func parseKeyedPlistNIB(reader: LCBoundedFileReader, maxItems: Int) -> LCResourceInspectionReport? {
        guard reader.fileSize <= UInt64(maxNIBReadBytes),
              let data = try? reader.readData(offset: 0, count: Int(reader.fileSize)),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              LCKeyedArchiverDecoder.isKeyedArchive(plist) else { return nil }
        let objects = (plist as? [String: Any])?["$objects"] as? [Any] ?? []
        let classes = objects.compactMap { ($0 as? [String: Any])?["$classname"] as? String }.map { "class \($0)" }
        return LCResourceInspectionReport(
            format: "Keyed NIB (bplist00)",
            summary: "Keyed NIB archive with \(objects.count) archived objects and \(classes.count) classes",
            metadata: ["Archived Objects": "\(objects.count)", "Classes": "\(classes.count)", "File Size": "\(reader.fileSize) B"],
            items: Array(classes.prefix(maxItems))
        )
    }

    // MARK: - Zstandard (.zst) & Debian (.deb)

    private static func parseZstdFrame(reader: LCBoundedFileReader, header: Data) -> LCResourceInspectionReport {
        var metadata: [String: String] = ["Compressed Size": "\(reader.fileSize) B"]
        if header.count >= 5 {
            let fhd = header[header.startIndex + 4]
            let fcsFlag = (fhd >> 6) & 0x3, singleSegment = ((fhd >> 5) & 0x1) != 0
            metadata["Single Segment"] = singleSegment ? "yes" : "no"
            metadata["Content Checksum"] = ((fhd >> 2) & 0x1) != 0 ? "yes" : "no"
            let dictFlag = fhd & 0x3
            let off = 5 + (singleSegment ? 0 : 1) + (dictFlag == 0 ? 0 : (1 << Int(dictFlag - 1)))
            let fcsBytes = (fcsFlag == 0 && singleSegment) ? 1 : (fcsFlag == 0 ? 0 : (1 << Int(fcsFlag)))
            if fcsBytes > 0, off + fcsBytes <= header.count {
                var size: UInt64 = 0
                for i in 0..<fcsBytes { size |= UInt64(header[header.startIndex + off + i]) << UInt64(i * 8) }
                if fcsFlag == 1 { size += 256 }
                metadata["Uncompressed Size"] = "\(size) B"
            }
        }
        let uncomp = metadata["Uncompressed Size"].map { " -> \($0) uncompressed" } ?? ""
        return LCResourceInspectionReport(
            format: "Zstandard Archive (.zst)",
            summary: "Zstandard frame (\(reader.fileSize) B compressed\(uncomp))",
            metadata: metadata,
            items: []
        )
    }

    private static func parseDebArchive(reader: LCBoundedFileReader, maxItems: Int) -> LCResourceInspectionReport? {
        var offset: UInt64 = 8
        var members: [String] = []
        var hasZstd = false
        var compModes = Set<String>()

        while offset + 60 <= reader.fileSize && members.count < min(maxItems, 64) {
            guard let hdr = try? reader.readData(offset: offset, count: 60),
                  hdr[hdr.startIndex + 58] == 0x60, hdr[hdr.startIndex + 59] == 0x0A else { break }
            let name = String(decoding: hdr[hdr.startIndex ..< hdr.startIndex + 16], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let sizeStr = String(decoding: hdr[hdr.startIndex + 48 ..< hdr.startIndex + 58], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            guard let memberSize = UInt64(sizeStr) else { break }

            let payloadOff = offset + 60
            var note = ""
            if memberSize >= 4, let m = try? reader.readUInt32(offset: payloadOff, bigEndian: false), m == 0xFD2F_B528 {
                hasZstd = true; note = " [zstd]"; compModes.insert("zstd")
            } else if name.hasSuffix(".zst") { hasZstd = true; compModes.insert("zstd") }
            else if name.hasSuffix(".xz") || name.hasSuffix(".lzma") { compModes.insert("xz/lzma") }
            else if name.hasSuffix(".gz") { compModes.insert("gzip") }

            members.append("\(name) (\(memberSize) B)\(note)")
            let (nextOff, ov) = payloadOff.addingReportingOverflow(memberSize + (memberSize % 2))
            if ov || nextOff <= offset { break }
            offset = nextOff
        }
        guard !members.isEmpty else { return nil }
        let comp = compModes.sorted().joined(separator: ", ")
        let format = hasZstd ? "Debian Package (Zstd .deb)" : "Debian Package (.deb)"
        return LCResourceInspectionReport(
            format: format,
            summary: "\(format): \(members.count) members (\(comp.isEmpty ? "uncompressed" : comp))",
            metadata: ["Members": "\(members.count)", "Compression": comp.isEmpty ? "none" : comp, "Zstd Payload": hasZstd ? "yes" : "no", "File Size": "\(reader.fileSize) B"],
            items: members
        )
    }
}
