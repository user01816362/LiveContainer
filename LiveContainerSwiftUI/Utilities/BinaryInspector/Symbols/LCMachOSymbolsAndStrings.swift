//
//  LCMachOSymbolsAndStrings.swift
//  LiveContainerSwiftUI
//
//  `LC_FUNCTION_STARTS` ULEB128 decoder, `LC_DYLD_EXPORTS_TRIE` ULEB128 walker,
//  bounded `LC_SYMTAB` parser, and categorized `__cstring` / `__cfstring`
//  string extractor.
//

import Foundation
import MachO

// MARK: - LC_FUNCTION_STARTS Decoder

/// Decodes ULEB128 delta-encoded function start addresses from `LC_FUNCTION_STARTS`.
enum LCMachOFunctionStartsParser {
    static func extractFunctionStarts(
        context: LCMachOParsedSliceContext,
        rootURL: URL? = nil,
        needsSecurityScope: Bool = false,
        maxFunctions: Int = 200_000
    ) throws -> [LCMachOFunctionStart] {
        guard maxFunctions > 0,
              let funcOff = context.functionStartsOffset,
              context.functionStartsSize > 0 else {
            return []
        }

        let sliceOffset = context.overview.selectedSlice.fileOffset
        let sliceSize = context.overview.selectedSlice.size
        guard funcOff < sliceSize else { return [] }

        guard let textSegment = context.overview.segments.first(where: { $0.name == "__TEXT" }) else {
            return []
        }
        let textStart = textSegment.vmAddress
        let (rawTextEnd, textEndOv) = textSegment.vmAddress.addingReportingOverflow(textSegment.vmSize)
        let textEnd = textEndOv ? UInt64.max : rawTextEnd

        let scopeRoot = rootURL ?? context.overview.fileURL
        return try LCFileExplorerService.withSecurityScope(rootURL: scopeRoot, needsSecurityScope: needsSecurityScope) {
            let reader = try LCBoundedFileReader(url: context.overview.fileURL)
            let avail = sliceSize - funcOff
            let readSize = Int(min(UInt64(context.functionStartsSize), min(avail, UInt64(LCBoundedFileReader.maxSingleReadBytes))))
            guard readSize > 0 else { return [] }

            let data = try reader.readSliceData(
                sliceOffset: sliceOffset,
                sliceSize: sliceSize,
                relativeOffset: funcOff,
                count: readSize
            )

            var starts: [UInt64] = []
            starts.reserveCapacity(min(readSize / 2, maxFunctions))
            var cursor = 0
            var currentAddr = textStart

            while cursor < data.count && starts.count < maxFunctions {
                try Task.checkCancellation()
                guard let delta = readULEB128(data, cursor: &cursor, limit: data.count) else {
                    break
                }
                if delta == 0 {
                    break
                }
                let (nextAddr, addOv) = currentAddr.addingReportingOverflow(delta)
                guard !addOv else { break }
                currentAddr = nextAddr
                starts.append(currentAddr)
            }

            guard !starts.isEmpty else { return [] }

            // If capped at maxFunctions, peek one more non-zero delta so the last capped entry has an exact endAddress
            var nextAddressAfterCap: UInt64?
            if starts.count == maxFunctions && cursor < data.count {
                if let extraDelta = readULEB128(data, cursor: &cursor, limit: data.count), extraDelta != 0 {
                    let (peekAddr, ov) = currentAddr.addingReportingOverflow(extraDelta)
                    if !ov {
                        nextAddressAfterCap = peekAddr
                    }
                }
            }

            // Precompute __TEXT section end bounds for the final function in __TEXT
            let textSections = textSegment.sections
            var results: [LCMachOFunctionStart] = []
            results.reserveCapacity(starts.count)

            for idx in 0..<starts.count {
                try Task.checkCancellation()
                let start = starts[idx]
                let endAddr: UInt64?

                if idx + 1 < starts.count {
                    let candidateEnd = starts[idx + 1]
                    let clampedEnd = start < textEnd ? min(candidateEnd, textEnd) : candidateEnd
                    endAddr = clampedEnd >= start ? clampedEnd : nil
                } else if let nextAddr = nextAddressAfterCap {
                    let clampedEnd = start < textEnd ? min(nextAddr, textEnd) : nextAddr
                    endAddr = clampedEnd >= start ? clampedEnd : nil
                } else if let sec = textSections.first(where: { s in
                    let (sEnd, sOv) = s.vmAddress.addingReportingOverflow(s.size)
                    let clampedSEnd = sOv ? textEnd : min(sEnd, textEnd)
                    return start >= s.vmAddress && start < clampedSEnd
                }) {
                    let (sEnd, sOv) = sec.vmAddress.addingReportingOverflow(sec.size)
                    let clampedSEnd = sOv ? textEnd : min(sEnd, textEnd)
                    endAddr = clampedSEnd >= start ? clampedSEnd : nil
                } else if start < textEnd {
                    endAddr = textEnd
                } else {
                    endAddr = nil
                }

                let fnSize = endAddr.map { $0 - start }
                results.append(LCMachOFunctionStart(
                    startAddress: start,
                    endAddress: endAddr,
                    size: fnSize
                ))
            }

            return results
        }
    }

    private static func readULEB128(_ data: Data, cursor: inout Int, limit: Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        let safeLimit = min(limit, data.count)
        let base = data.startIndex
        while cursor < safeLimit && shift < 64 {
            let byte = data[base + cursor]
            cursor += 1
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return result
            }
            shift += 7
        }
        return nil
    }
}

// MARK: - Exports Trie & Symbol Table Parser

/// Extracts exported symbols from `LC_DYLD_EXPORTS_TRIE` and symbol table
/// entries from `LC_SYMTAB`, demangling Swift and C++ names automatically.
enum LCMachOSymbolsParser {
    private static let maxExports = 50_000
    private static let maxSymtabSymbols = 100_000
    private static let maxTrieDepth = 64

    static func parseSymbols(
        context: LCMachOParsedSliceContext,
        rootURL: URL? = nil,
        needsSecurityScope: Bool = false
    ) throws -> LCMachOSymbolsResult {
        let scopeRoot = rootURL ?? context.overview.fileURL
        return try LCFileExplorerService.withSecurityScope(rootURL: scopeRoot, needsSecurityScope: needsSecurityScope) {
            let reader = try LCBoundedFileReader(url: context.overview.fileURL)
            let sliceOffset = context.overview.selectedSlice.fileOffset
            let sliceSize = context.overview.selectedSlice.size
            let preferredBase = context.vmMap.preferredLoadAddress
            var symbols: [LCMachOSymbolInfo] = []
            var seenKeys = Set<String>()
            var diagnostics: [String] = []
            var truncated = false

            guard !context.overview.selectedSlice.isByteSwapped else {
                return LCMachOSymbolsResult(symbols: [], exportCount: 0, symtabCount: 0, wasTruncated: false, diagnostics: ["Byte-swapped slices are not supported for symbol decoding."])
            }

            // 1. LC_DYLD_EXPORTS_TRIE (modern iOS 15–27 exports)
            var exportCount = 0
            if let expOff = context.exportsTrieOffset, context.exportsTrieSize > 0, expOff < sliceSize {
                let avail = sliceSize - expOff
                let size = Int(min(UInt64(context.exportsTrieSize), min(avail, UInt64(LCBoundedFileReader.maxSingleReadBytes))))
                if let trieData = try? reader.readSliceData(
                    sliceOffset: sliceOffset,
                    sliceSize: sliceSize,
                    relativeOffset: expOff,
                    count: size
                ) {
                    let exports = walkExportsTrie(
                        data: trieData,
                        preferredBase: preferredBase,
                        truncated: &truncated,
                        diagnostics: &diagnostics
                    )
                    exportCount = exports.count
                    for item in exports {
                        let key = "E:\(item.rawName):\(item.address)"
                        if seenKeys.insert(key).inserted {
                            symbols.append(item)
                        }
                    }
                }
            }

            // 2. LC_SYMTAB (nlist_64 / nlist)
            var symtabParsed = 0
            if let symOff = context.symtabOffset,
               let strOff = context.strtabOffset,
               context.symtabCount > 0,
               context.strtabSize > 0,
               symOff < sliceSize,
               strOff < sliceSize {
                let is64 = context.overview.selectedSlice.is64Bit
                let entrySize = is64 ? 16 : 12
                let maxByReadCap = LCBoundedFileReader.maxSingleReadBytes / entrySize
                let maxBySlice = Int(min((sliceSize - symOff) / UInt64(entrySize), UInt64(Int.max)))
                let countToRead = min(Int(context.symtabCount), min(maxSymtabSymbols, min(maxByReadCap, maxBySlice)))
                if countToRead < Int(context.symtabCount) {
                    truncated = true
                    diagnostics.append("Symbol table capped at \(countToRead) of \(context.symtabCount) entries.")
                }

                let strReadSize = Int(min(UInt64(context.strtabSize), min(sliceSize - strOff, UInt64(LCBoundedFileReader.maxSingleReadBytes))))
                if countToRead > 0, strReadSize > 0,
                   let symData = try? reader.readSliceData(
                       sliceOffset: sliceOffset,
                       sliceSize: sliceSize,
                       relativeOffset: symOff,
                       count: countToRead * entrySize
                   ),
                   let strData = try? reader.readSliceData(
                       sliceOffset: sliceOffset,
                       sliceSize: sliceSize,
                       relativeOffset: strOff,
                       count: strReadSize
                   ) {
                    symbols.reserveCapacity(symbols.count + countToRead)
                    for i in 0..<countToRead {
                        if Task.isCancelled { break }
                        let pos = i * entrySize
                        guard let strx = symData.lcReadUInt32(at: pos), strx > 0 else { continue }
                        let nType = symData[pos + 4]
                        // Skip STAB debug records (N_STAB = 0xe0)
                        if (nType & 0xE0) != 0 { continue }

                        let strIdx = Int(strx)
                        guard strIdx < strData.count else { continue }
                        let rawName = strData.lcReadCString(at: strIdx, maxLength: 512)
                        guard !rawName.isEmpty else { continue }

                        let addr: UInt64
                        if is64 {
                            addr = symData.lcReadUInt64(at: pos + 8) ?? 0
                        } else {
                            addr = UInt64(symData.lcReadUInt32(at: pos + 8) ?? 0)
                        }

                        let typeField = nType & 0x0E // N_TYPE
                        let isExt = (nType & 0x01) != 0 // N_EXT
                        let scope: LCMachOSymbolScope
                        if typeField == 0x00 { // N_UNDF
                            scope = .undefined
                        } else if isExt {
                            scope = .external
                        } else {
                            scope = .local
                        }

                        let key = "\(scope.rawValue):\(rawName):\(addr)"
                        guard seenKeys.insert(key).inserted else { continue }
                        let demangled = LCDemangler.demangleIfNeeded(rawName)
                        let isSwift = LCDemangler.isSwiftMangled(rawName)
                        let isObjC = rawName.contains("OBJC_") || rawName.hasPrefix("-[") || rawName.hasPrefix("+[")
                        symbols.append(LCMachOSymbolInfo(
                            id: key,
                            rawName: rawName,
                            demangledName: demangled,
                            address: addr,
                            scope: scope,
                            isSwift: isSwift,
                            isObjC: isObjC
                        ))
                        symtabParsed += 1
                    }
                }
            }

            return LCMachOSymbolsResult(
                symbols: symbols,
                exportCount: exportCount,
                symtabCount: symtabParsed,
                wasTruncated: truncated,
                diagnostics: diagnostics
            )
        }
    }

    private static func walkExportsTrie(
        data: Data,
        preferredBase: UInt64,
        truncated: inout Bool,
        diagnostics: inout [String]
    ) -> [LCMachOSymbolInfo] {
        guard !data.isEmpty else { return [] }
        var results: [LCMachOSymbolInfo] = []
        var stack: [(offset: Int, prefix: String, depth: Int)] = [(0, "", 0)]
        var visitedOffsets = Set<Int>()

        while let frame = stack.popLast() {
            if Task.isCancelled { break }
            if results.count >= maxExports {
                truncated = true
                diagnostics.append("Exports trie capped at \(maxExports) symbols.")
                break
            }
            guard frame.offset >= 0, frame.offset < data.count, frame.depth <= maxTrieDepth else { continue }
            guard visitedOffsets.insert(frame.offset).inserted else { continue }

            var cursor = frame.offset
            guard let rawTerminalSize = readULEB128(data, cursor: &cursor, limit: data.count),
                  let termSize = Int(exactly: rawTerminalSize),
                  termSize <= data.count - cursor else {
                continue
            }
            let childrenStart = cursor + termSize

            if termSize > 0 && !frame.prefix.isEmpty {
                var termCursor = cursor
                let flags = readULEB128(data, cursor: &termCursor, limit: childrenStart) ?? 0
                let kind = flags & 0x03
                let isReexport = (flags & 0x08) != 0
                let isStubAndResolver = (flags & 0x10) != 0
                var address: UInt64 = 0
                if !isReexport {
                    let rawVal = readULEB128(data, cursor: &termCursor, limit: childrenStart) ?? 0
                    if kind == 2 { // EXPORT_SYMBOL_FLAGS_KIND_ABSOLUTE (already absolute)
                        address = rawVal
                    } else if isStubAndResolver {
                        address = preferredBase &+ rawVal
                    } else {
                        address = preferredBase &+ rawVal
                    }
                }
                let rawName = frame.prefix
                let demangled = LCDemangler.demangleIfNeeded(rawName)
                results.append(LCMachOSymbolInfo(
                    id: "E:\(rawName):\(address)",
                    rawName: rawName,
                    demangledName: demangled,
                    address: address,
                    scope: .exported,
                    isSwift: LCDemangler.isSwiftMangled(rawName),
                    isObjC: rawName.contains("OBJC_")
                ))
            }

            cursor = childrenStart
            guard cursor < data.count else { continue }
            let childCount = Int(data[cursor])
            cursor += 1

            for _ in 0..<childCount {
                guard cursor < data.count else { break }
                // Scan raw bytes for the actual NUL terminator so cursor never desyncs on invalid UTF-8
                let slice = data[cursor..<data.count]
                guard let nulIdx = slice.firstIndex(of: 0) else { break }
                let edgeBytes = slice[..<nulIdx]
                let edgeLabel = String(decoding: edgeBytes.prefix(512), as: UTF8.self)
                cursor = nulIdx + 1
                guard cursor < data.count,
                      let rawNextOffset = readULEB128(data, cursor: &cursor, limit: data.count),
                      let nextOff = Int(exactly: rawNextOffset),
                      nextOff < data.count else {
                    break
                }
                stack.append((nextOff, frame.prefix + edgeLabel, frame.depth + 1))
            }
        }
        return results
    }

    private static func readULEB128(_ data: Data, cursor: inout Int, limit: Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        let safeLimit = min(limit, data.count)
        while cursor < safeLimit && shift < 64 {
            let byte = data[cursor]
            cursor += 1
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return result
            }
            shift += 7
        }
        return nil
    }
}

// MARK: - Bounded Strings Extractor

/// Extracts printable UTF-8/ASCII strings from `__TEXT,__cstring` and
/// optionally `CFConstantString` entries from `__DATA.__cfstring` / `__DATA_CONST.__cfstring`
/// with strict byte/count caps and automatic URL/scheme/path/identifier classification.
enum LCMachOStringsParser {
    private static let minLength = 4
    private static let maxCFStringCharLength: UInt64 = 2048
    // CoreFoundation CFString flag bit indicating UTF-16LE Unicode storage (vs 8-bit ASCII/UTF-8)
    private static let cfStringFlagUnicode: UInt64 = 0x10

    static func extractStrings(
        context: LCMachOParsedSliceContext,
        rootURL: URL? = nil,
        needsSecurityScope: Bool = false,
        maxSectionBytes: Int = 4 * 1024 * 1024,
        maxStrings: Int = 50_000,
        includeCFStrings: Bool = true
    ) throws -> LCMachOStringsResult {
        if context.overview.header.isEncrypted {
            throw LCMachOInspectorError.encryptedBinaryCannotDump
        }

        let byteBudget = UInt64(max(0, maxSectionBytes))
        let stringCap = max(0, maxStrings)
        if byteBudget == 0 || stringCap == 0 {
            return LCMachOStringsResult(entries: [], wasTruncated: false, diagnostics: [])
        }

        let scopeRoot = rootURL ?? context.overview.fileURL
        return try LCFileExplorerService.withSecurityScope(rootURL: scopeRoot, needsSecurityScope: needsSecurityScope) {
            let reader = try LCBoundedFileReader(url: context.overview.fileURL)
            let vmMap = context.vmMap
            let fixups = context.chainedFixups

            var entries: [LCMachOStringEntry] = []
            var seenValues = Set<String>()
            var diagnostics: [String] = []
            var truncated = false
            var scannedCStringBytes: UInt64 = 0

            // 1. Scan UTF-8/ASCII `__cstring` sections (exclude raw `__ustring` from byte NUL splitting)
            let cstringSections = vmMap.sections.filter { $0.sectionName == "__cstring" }
            for section in cstringSections {
                if Task.isCancelled || entries.count >= stringCap { break }
                guard section.size > 0, section.fileOffset < vmMap.sliceSize else { continue }
                let remainingBudget = byteBudget > scannedCStringBytes ? byteBudget - scannedCStringBytes : 0
                if remainingBudget == 0 {
                    truncated = true
                    diagnostics.append("String scan capped at \(byteBudget / (1024 * 1024)) MiB of string data.")
                    break
                }
                let availInSlice = vmMap.sliceSize - section.fileOffset
                let readCap = min(remainingBudget, UInt64(LCBoundedFileReader.maxSingleReadBytes))
                let toRead = Int(min(section.size, min(availInSlice, readCap)))
                if UInt64(toRead) < section.size {
                    truncated = true
                    diagnostics.append("Section \(section.sectionName) partially scanned (capped at \(readCap) B).")
                }
                guard toRead > 0,
                      let data = try? reader.readSliceData(
                          sliceOffset: vmMap.sliceOffset,
                          sliceSize: vmMap.sliceSize,
                          relativeOffset: section.fileOffset,
                          count: toRead
                      ) else {
                    continue
                }
                scannedCStringBytes += UInt64(data.count)

                data.withUnsafeBytes { raw in
                    guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                    var start = 0
                    let count = data.count
                    while start < count {
                        if Task.isCancelled { break }
                        if entries.count >= stringCap {
                            truncated = true
                            diagnostics.append("Extracted strings capped at \(stringCap) unique entries.")
                            break
                        }
                        var end = start
                        while end < count && bytes[end] != 0 {
                            end += 1
                        }
                        let len = end - start
                        if len >= minLength && len <= 1024 {
                            let slice = Data(bytes: bytes.advanced(by: start), count: len)
                            if let str = String(data: slice, encoding: .utf8),
                               isMeaningfulString(str),
                               seenValues.insert(str).inserted {
                                let fileOff = vmMap.sliceOffset + section.fileOffset + UInt64(start)
                                let vmAddr = section.vmAddress &+ UInt64(start)
                                entries.append(LCMachOStringEntry(
                                    value: str,
                                    fileOffset: fileOff,
                                    vmAddress: vmAddr,
                                    sectionName: section.sectionName,
                                    category: classify(str)
                                ))
                            }
                        }
                        start = end + 1
                    }
                }
            }

            // 2. Optionally walk 64-bit `__DATA.__cfstring` / `__DATA_CONST.__cfstring` structs
            if includeCFStrings,
               !Task.isCancelled,
               entries.count < stringCap,
               context.overview.selectedSlice.is64Bit,
               !context.overview.selectedSlice.isByteSwapped {
                let cfSections = vmMap.sections(named: "__cfstring")
                var scannedCFBytes: UInt64 = 0
                let structSize = 32

                for section in cfSections {
                    if Task.isCancelled || entries.count >= stringCap { break }
                    guard section.size >= UInt64(structSize), section.fileOffset < vmMap.sliceSize else { continue }
                    let remainingCF = byteBudget > scannedCFBytes ? byteBudget - scannedCFBytes : 0
                    if remainingCF < UInt64(structSize) {
                        truncated = true
                        diagnostics.append("CFString scan capped at \(byteBudget) B.")
                        break
                    }
                    let availInSlice = vmMap.sliceSize - section.fileOffset
                    let readCap = min(remainingCF, UInt64(LCBoundedFileReader.maxSingleReadBytes))
                    let rawRead = Int(min(section.size, min(availInSlice, readCap)))
                    let alignedRead = (rawRead / structSize) * structSize
                    if UInt64(alignedRead) < section.size {
                        truncated = true
                        diagnostics.append("Section \(section.segmentName),\(section.sectionName) partially scanned.")
                    }
                    guard alignedRead >= structSize,
                          let cfData = try? reader.readSliceData(
                              sliceOffset: vmMap.sliceOffset,
                              sliceSize: vmMap.sliceSize,
                              relativeOffset: section.fileOffset,
                              count: alignedRead
                          ) else {
                        continue
                    }
                    scannedCFBytes += UInt64(cfData.count)

                    let entryCount = cfData.count / structSize
                    for i in 0..<entryCount {
                        if Task.isCancelled { break }
                        if entries.count >= stringCap {
                            truncated = true
                            diagnostics.append("Extracted strings capped at \(stringCap) unique entries.")
                            break
                        }
                        let off = i * structSize
                        let entryVM = section.vmAddress &+ UInt64(off)
                        // 64-bit CFConstantString:
                        // 0: isa (u64), 8: flags (u64), 16: dataPtr (u64), 24: length (u64)
                        let flags = cfData.lcReadUInt64(at: off + 8) ?? 0
                        let rawDataPtr = cfData.lcReadUInt64(at: off + 16) ?? 0
                        let charCount = cfData.lcReadUInt64(at: off + 24) ?? 0

                        guard charCount >= UInt64(minLength), charCount <= maxCFStringCharLength else {
                            continue
                        }
                        guard let dataVM = fixups.resolvePointer(rawValue: rawDataPtr, atVMAddress: entryVM &+ 16).vmAddress,
                              dataVM != 0,
                              let dataFileOff = vmMap.fileOffset(forVMAddress: dataVM) else {
                            continue
                        }

                        let isUTF16 = (flags & cfStringFlagUnicode) != 0
                        let byteCount = isUTF16 ? Int(charCount) * 2 : Int(charCount)
                        guard let strBytes = try? reader.readData(offset: dataFileOff, count: byteCount) else {
                            continue
                        }
                        let decoded: String?
                        if isUTF16 {
                            decoded = String(data: strBytes, encoding: .utf16LittleEndian)
                        } else {
                            decoded = String(data: strBytes, encoding: .utf8) ?? String(data: strBytes, encoding: .isoLatin1)
                        }
                        guard let str = decoded,
                              isMeaningfulString(str),
                              seenValues.insert(str).inserted else {
                            continue
                        }

                        entries.append(LCMachOStringEntry(
                            value: str,
                            fileOffset: dataFileOff,
                            vmAddress: dataVM,
                            sectionName: section.sectionName,
                            category: classify(str)
                        ))
                    }
                }
            }

            return LCMachOStringsResult(entries: entries, wasTruncated: truncated, diagnostics: diagnostics)
        }
    }

    private static func isMeaningfulString(_ s: String) -> Bool {
        var printable = 0
        for scalar in s.unicodeScalars {
            if scalar.value >= 0x20 && scalar.value != 0x7F {
                printable += 1
            } else if scalar.value != 0x09 && scalar.value != 0x0A && scalar.value != 0x0D {
                return false
            }
        }
        return printable >= minLength
    }

    private static func classify(_ s: String) -> LCMachOStringCategory {
        let lower = s.lowercased()
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("wss://") || lower.hasPrefix("ws://") {
            return .url
        }
        if let range = s.range(of: "://"), range.lowerBound > s.startIndex {
            let scheme = s[..<range.lowerBound]
            if scheme.count <= 24 && scheme.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }) {
                return .urlScheme
            }
        }
        if s.hasPrefix("/") || s.hasPrefix("@rpath/") || s.hasPrefix("@executable_path/") || s.hasPrefix("@loader_path/") {
            return .path
        }
        if (s.hasPrefix("com.") || s.hasPrefix("org.") || s.hasPrefix("io.") || s.hasPrefix("net.") || s.hasPrefix("group."))
            && !s.contains(" ") {
            return .identifier
        }
        return .general
    }
}
