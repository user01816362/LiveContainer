//
//  LCMachOSwiftAndSymbols.swift
//  LiveContainerSwiftUI
//
//  Runtime Swift/C++ demangler via `dlsym(RTLD_DEFAULT, ...)`, Swift 5+
//  metadata section reader (`__swift5_types`, `__swift5_protos`, `__swift5_proto`,
//  `__swift5_assocty`, `__swift5_fieldmd`), `LC_FUNCTION_STARTS` ULEB128 decoder,
//  `LC_DYLD_EXPORTS_TRIE` ULEB128 walker, bounded `LC_SYMTAB` parser, and
//  categorized `__cstring` / `__cfstring` string extractor.
//

import Darwin
import Foundation
import MachO

// MARK: - Runtime Swift & C++ Demangler

/// Zero-dependency runtime symbol demangler using the host iOS Swift and C++ ABI runtimes.
enum LCDemangler {
    private typealias SwiftDemangleFn = @convention(c) (
        UnsafePointer<CChar>?,
        Int,
        UnsafeMutablePointer<CChar>?,
        UnsafeMutablePointer<Int>?,
        UInt32
    ) -> UnsafeMutablePointer<CChar>?

    private typealias CxaDemangleFn = @convention(c) (
        UnsafePointer<CChar>?,
        UnsafeMutablePointer<CChar>?,
        UnsafeMutablePointer<Int>?,
        UnsafeMutablePointer<Int32>?
    ) -> UnsafeMutablePointer<CChar>?

    /// Equivalent to C macro `RTLD_DEFAULT` (`(void *)-2`), which Swift cannot import directly.
    private static var rtldDefault: UnsafeMutableRawPointer? {
        UnsafeMutableRawPointer(bitPattern: -2)
    }

    private static let swiftDemangleSym: SwiftDemangleFn? = {
        guard let ptr = dlsym(rtldDefault, "swift_demangle") else { return nil }
        return unsafeBitCast(ptr, to: SwiftDemangleFn.self)
    }()

    private static let cxaDemangleSym: CxaDemangleFn? = {
        guard let ptr = dlsym(rtldDefault, "__cxa_demangle") else { return nil }
        return unsafeBitCast(ptr, to: CxaDemangleFn.self)
    }()

    /// Demangles Swift (`$s`, `_$s`, `_T`, `$S`) or Itanium C++ (`_Z`, `__Z`) symbols when possible.
    static func demangleIfNeeded(_ symbol: String) -> String {
        guard !symbol.isEmpty else { return symbol }

        if isSwiftMangled(symbol), let fn = swiftDemangleSym {
            let input = symbol.hasPrefix("_$s") || symbol.hasPrefix("_$S")
                ? String(symbol.dropFirst())
                : symbol
            if let demangled = input.withCString({ cstr -> String? in
                guard let out = fn(cstr, strlen(cstr), nil, nil, 0) else { return nil }
                defer { free(out) }
                return String(cString: out)
            }), !demangled.isEmpty {
                return demangled
            }
        }

        if isCxxMangled(symbol), let fn = cxaDemangleSym {
            let input = symbol.hasPrefix("__Z") ? String(symbol.dropFirst()) : symbol
            if let demangled = input.withCString({ cstr -> String? in
                var status: Int32 = 0
                guard let out = fn(cstr, nil, nil, &status) else { return nil }
                defer { free(out) }
                return status == 0 ? String(cString: out) : nil
            }), !demangled.isEmpty {
                return demangled
            }
        }

        return symbol
    }

    static func isSwiftMangled(_ symbol: String) -> Bool {
        symbol.hasPrefix("$s") || symbol.hasPrefix("_$s")
            || symbol.hasPrefix("$S") || symbol.hasPrefix("_$S")
            || symbol.hasPrefix("_T0") || symbol.hasPrefix("_Tt")
            || symbol.hasPrefix("$e") || symbol.hasPrefix("_$e")
    }

    static func isCxxMangled(_ symbol: String) -> Bool {
        symbol.hasPrefix("_Z") || symbol.hasPrefix("__Z")
    }
}

// MARK: - Swift Metadata Parser

/// Reads Swift nominal type descriptors (`__swift5_types`), protocol descriptors
/// (`__swift5_protos`), protocol conformance descriptors (`__swift5_proto`),
/// associated type descriptors (`__swift5_assocty`), and field descriptors (`__swift5_fieldmd`).
enum LCMachOSwiftParser {
    private static let maxTypes = 15_000
    private static let maxProtocols = 5_000
    private static let maxConformances = 20_000
    private static let maxAssociatedTypes = 10_000
    private static let maxFieldsPerType = 512
    private static let maxAssocRecordsPerDescriptor = 256
    private static let fastDataMask64: UInt64 = 0x0000_7FFF_FFFF_FFF8

    static func parseMetadata(
        context: LCMachOParsedSliceContext,
        rootURL: URL? = nil,
        needsSecurityScope: Bool = false
    ) throws -> LCSwiftMetadataResult {
        if context.overview.header.isEncrypted {
            throw LCMachOInspectorError.encryptedBinaryCannotDump
        }
        guard !context.overview.selectedSlice.isByteSwapped else {
            return LCSwiftMetadataResult(
                types: [],
                conformances: [],
                associatedTypes: [],
                diagnostics: ["Byte-swapped slices are not supported for Swift metadata."],
                wasTruncated: false
            )
        }

        let scopeRoot = rootURL ?? context.overview.fileURL
        return try LCFileExplorerService.withSecurityScope(rootURL: scopeRoot, needsSecurityScope: needsSecurityScope) {
            let reader = try LCBoundedFileReader(url: context.overview.fileURL)
            let vmMap = context.vmMap
            let fixups = context.chainedFixups
            var types: [LCSwiftTypeInfo] = []
            var conformances: [LCSwiftConformanceInfo] = []
            var associatedTypes: [LCSwiftAssociatedTypeInfo] = []
            var diagnostics: [String] = []
            var truncated = false
            var seenAddresses = Set<UInt64>()
            var seenConformances = Set<UInt64>()

            // 1. __swift5_types: array of 32-bit signed relative pointers to TargetTypeContextDescriptor
            for section in vmMap.sections(named: "__swift5_types") {
                guard section.size >= 4, section.size <= UInt64(LCBoundedFileReader.maxSingleReadBytes) else { continue }
                guard let relData = try? reader.readSliceData(
                    sliceOffset: vmMap.sliceOffset,
                    sliceSize: vmMap.sliceSize,
                    relativeOffset: section.fileOffset,
                    count: Int(section.size)
                ) else { continue }

                let count = relData.count / 4
                for i in 0..<count {
                    if Task.isCancelled { break }
                    if types.count >= maxTypes {
                        truncated = true
                        diagnostics.append("Swift type list capped at \(maxTypes) types.")
                        break
                    }
                    guard let rel = relData.lcReadInt32(at: i * 4), rel != 0 else { continue }
                    let entryVM = section.vmAddress &+ UInt64(i * 4)
                    let descVM = addSigned(entryVM, offset: rel)
                    guard seenAddresses.insert(descVM).inserted else { continue }
                    if let parsed = parseTypeDescriptor(at: descVM, reader: reader, vmMap: vmMap, fixups: fixups) {
                        types.append(parsed)
                    }
                }
            }

            // 2. __swift5_protos: array of 32-bit signed relative pointers to TargetProtocolDescriptor
            var protoCount = 0
            for section in vmMap.sections(named: "__swift5_protos") {
                guard section.size >= 4, section.size <= UInt64(LCBoundedFileReader.maxSingleReadBytes) else { continue }
                guard let relData = try? reader.readSliceData(
                    sliceOffset: vmMap.sliceOffset,
                    sliceSize: vmMap.sliceSize,
                    relativeOffset: section.fileOffset,
                    count: Int(section.size)
                ) else { continue }

                let count = relData.count / 4
                for i in 0..<count {
                    if Task.isCancelled { break }
                    if protoCount >= maxProtocols {
                        truncated = true
                        diagnostics.append("Swift protocol list capped at \(maxProtocols) protocols.")
                        break
                    }
                    guard let rel = relData.lcReadInt32(at: i * 4), rel != 0 else { continue }
                    let entryVM = section.vmAddress &+ UInt64(i * 4)
                    let descVM = addSigned(entryVM, offset: rel)
                    guard seenAddresses.insert(descVM).inserted else { continue }
                    if let proto = parseProtocolDescriptor(at: descVM, reader: reader, vmMap: vmMap, fixups: fixups) {
                        types.append(proto)
                        protoCount += 1
                    }
                }
            }

            // 3. __swift5_proto: array of 32-bit signed relative pointers to TargetProtocolConformanceDescriptor
            for section in vmMap.sections(named: "__swift5_proto") {
                guard section.size >= 4, section.size <= UInt64(LCBoundedFileReader.maxSingleReadBytes) else { continue }
                guard let relData = try? reader.readSliceData(
                    sliceOffset: vmMap.sliceOffset,
                    sliceSize: vmMap.sliceSize,
                    relativeOffset: section.fileOffset,
                    count: Int(section.size)
                ) else { continue }

                let count = relData.count / 4
                for i in 0..<count {
                    if Task.isCancelled { break }
                    if conformances.count >= maxConformances {
                        truncated = true
                        diagnostics.append("Swift protocol conformances capped at \(maxConformances) entries.")
                        break
                    }
                    guard let rel = relData.lcReadInt32(at: i * 4), rel != 0 else { continue }
                    let entryVM = section.vmAddress &+ UInt64(i * 4)
                    let descVM = addSigned(entryVM, offset: rel)
                    guard seenConformances.insert(descVM).inserted else { continue }
                    if let conf = parseConformanceDescriptor(at: descVM, reader: reader, vmMap: vmMap, fixups: fixups) {
                        conformances.append(conf)
                    }
                }
            }

            // 4. __swift5_assocty: contiguous variable-length AssociatedTypeDescriptor records
            for section in vmMap.sections(named: "__swift5_assocty") {
                guard section.size >= 16, section.fileOffset < vmMap.sliceSize else { continue }
                let availInSlice = vmMap.sliceSize - section.fileOffset
                let readCount = Int(min(section.size, min(availInSlice, UInt64(LCBoundedFileReader.maxSingleReadBytes))))
                guard readCount >= 16,
                      let secData = try? reader.readSliceData(
                          sliceOffset: vmMap.sliceOffset,
                          sliceSize: vmMap.sliceSize,
                          relativeOffset: section.fileOffset,
                          count: readCount
                      ) else { continue }

                parseAssociatedTypeSection(
                    data: secData,
                    sectionVMAddress: section.vmAddress,
                    reader: reader,
                    vmMap: vmMap,
                    fixups: fixups,
                    into: &associatedTypes,
                    diagnostics: &diagnostics,
                    truncated: &truncated
                )
            }

            return LCSwiftMetadataResult(
                types: types.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending },
                conformances: conformances.sorted {
                    if $0.typeName != $1.typeName {
                        return $0.typeName.localizedCaseInsensitiveCompare($1.typeName) == .orderedAscending
                    }
                    return $0.protocolName.localizedCaseInsensitiveCompare($1.protocolName) == .orderedAscending
                },
                associatedTypes: associatedTypes.sorted {
                    if $0.conformingTypeName != $1.conformingTypeName {
                        return $0.conformingTypeName.localizedCaseInsensitiveCompare($1.conformingTypeName) == .orderedAscending
                    }
                    return $0.protocolName.localizedCaseInsensitiveCompare($1.protocolName) == .orderedAscending
                },
                diagnostics: diagnostics,
                wasTruncated: truncated
            )
        }
    }

    private static func parseTypeDescriptor(
        at descVM: UInt64,
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        fixups: LCMachOChainedFixupsDecoder
    ) -> LCSwiftTypeInfo? {
        // TargetTypeContextDescriptor:
        // 0: flags (u32), 4: parent (s32 rel), 8: name (s32 rel),
        // 12: accessFunctionPtr (s32 rel), 16: fieldDescriptor (s32 rel)
        guard let off = vmMap.fileOffset(forVMAddress: descVM),
              let data = try? reader.readData(offset: off, count: 20) else {
            return nil
        }

        let flags = data.lcReadUInt32(at: 0) ?? 0
        let kindBits = flags & 0x1F
        let kind: LCSwiftTypeKind
        switch kindBits {
        case 16: kind = .classType
        case 17: kind = .structType
        case 18: kind = .enumType
        default: return nil
        }

        guard let qualifiedName = readContextDescriptorQualifiedName(
            at: descVM,
            preloadedHeader: data,
            reader: reader,
            vmMap: vmMap,
            fixups: fixups
        ) else {
            return nil
        }

        var fields: [LCSwiftFieldInfo] = []
        if let fieldRel = data.lcReadInt32(at: 16), fieldRel != 0 {
            let fieldDescVM = addSigned(descVM &+ 16, offset: fieldRel)
            fields = parseFieldDescriptor(at: fieldDescVM, reader: reader, vmMap: vmMap, fixups: fixups)
        }

        return LCSwiftTypeInfo(
            name: qualifiedName,
            kind: kind,
            vmAddress: descVM,
            fields: fields
        )
    }

    private static func parseProtocolDescriptor(
        at descVM: UInt64,
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        fixups: LCMachOChainedFixupsDecoder
    ) -> LCSwiftTypeInfo? {
        guard let off = vmMap.fileOffset(forVMAddress: descVM),
              let data = try? reader.readData(offset: off, count: 12) else {
            return nil
        }
        let flags = data.lcReadUInt32(at: 0) ?? 0
        guard (flags & 0x1F) == 3 else { return nil }
        guard let name = readContextDescriptorQualifiedName(
            at: descVM,
            preloadedHeader: data,
            reader: reader,
            vmMap: vmMap,
            fixups: fixups
        ) else {
            return nil
        }
        return LCSwiftTypeInfo(name: name, kind: .protocolType, vmAddress: descVM, fields: [])
    }

    private static func parseConformanceDescriptor(
        at descVM: UInt64,
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        fixups: LCMachOChainedFixupsDecoder
    ) -> LCSwiftConformanceInfo? {
        // TargetProtocolConformanceDescriptor:
        // 0: Protocol (RelativeIndirectablePointer<TargetProtocolDescriptor>)
        // 4: TypeRef (TargetTypeReference - 32-bit signed rel, kind encoded in Flags bits 3..5)
        // 8: WitnessTablePattern (s32 rel)
        // 12: Flags (u32 ConformanceFlags)
        guard let off = vmMap.fileOffset(forVMAddress: descVM),
              let data = try? reader.readData(offset: off, count: 16),
              let protoRel = data.lcReadInt32(at: 0),
              let typeRefRel = data.lcReadInt32(at: 4),
              let flags = data.lcReadUInt32(at: 12) else {
            return nil
        }

        // Resolve Protocol descriptor (bit 0 indicates indirect pointer via GOT/const)
        guard protoRel != 0 else { return nil }
        let protoIsIndirect = (protoRel & 1) != 0
        let protoTargetVM = addSigned(descVM, offset: protoRel & ~1)
        let protocolName: String?
        if protoIsIndirect {
            protocolName = resolveIndirectContextDescriptorName(at: protoTargetVM, reader: reader, vmMap: vmMap, fixups: fixups)
        } else {
            protocolName = readContextDescriptorQualifiedName(at: protoTargetVM, reader: reader, vmMap: vmMap, fixups: fixups)
        }
        guard let protocolName, !protocolName.isEmpty else { return nil }

        // Resolve conforming TypeRef using TypeReferenceKind (ConformanceFlags bits 3..5)
        guard typeRefRel != 0 else { return nil }
        let typeRefKind = (flags >> 3) & 0x7
        let typeRefBaseVM = descVM &+ 4
        let typeName: String?

        switch typeRefKind {
        case 0: // DirectTypeDescriptor
            let typeDescVM = addSigned(typeRefBaseVM, offset: typeRefRel)
            typeName = readContextDescriptorQualifiedName(at: typeDescVM, reader: reader, vmMap: vmMap, fixups: fixups)

        case 1: // IndirectTypeDescriptor
            let ptrVM = addSigned(typeRefBaseVM, offset: typeRefRel)
            typeName = resolveIndirectContextDescriptorName(at: ptrVM, reader: reader, vmMap: vmMap, fixups: fixups)

        case 2: // DirectObjCClassName
            let nameVM = addSigned(typeRefBaseVM, offset: typeRefRel)
            if let nameOff = vmMap.fileOffset(forVMAddress: nameVM),
               let rawName = try? reader.readCString(offset: nameOff, maxLength: 256),
               !rawName.isEmpty, isPrintableIdentifier(rawName) {
                typeName = LCDemangler.demangleIfNeeded(rawName)
            } else {
                typeName = nil
            }

        case 3: // IndirectObjCClass
            let ptrVM = addSigned(typeRefBaseVM, offset: typeRefRel)
            typeName = resolveIndirectObjCClassName(at: ptrVM, reader: reader, vmMap: vmMap, fixups: fixups)

        default:
            typeName = nil
        }

        guard let typeName, !typeName.isEmpty else { return nil }
        return LCSwiftConformanceInfo(
            typeName: typeName,
            protocolName: protocolName,
            vmAddress: descVM
        )
    }

    private static func parseAssociatedTypeSection(
        data: Data,
        sectionVMAddress: UInt64,
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        fixups: LCMachOChainedFixupsDecoder,
        into results: inout [LCSwiftAssociatedTypeInfo],
        diagnostics: inout [String],
        truncated: inout Bool
    ) {
        var cursor = 0
        while cursor + 16 <= data.count {
            if Task.isCancelled { break }
            if results.count >= maxAssociatedTypes {
                truncated = true
                diagnostics.append("Swift associated types capped at \(maxAssociatedTypes) entries.")
                break
            }

            // AssociatedTypeDescriptor:
            // 0: ConformingTypeName (s32 rel), 4: ProtocolTypeName (s32 rel),
            // 8: NumAssociatedTypes (u32), 12: AssociatedTypeRecordSize (u32)
            guard let confRel = data.lcReadInt32(at: cursor),
                  let protoRel = data.lcReadInt32(at: cursor + 4),
                  let numRaw = data.lcReadUInt32(at: cursor + 8),
                  let recSizeRaw = data.lcReadUInt32(at: cursor + 12) else {
                break
            }

            let recordSize = Int(recSizeRaw)
            let numRecords = Int(numRaw)
            guard recordSize >= 8, recordSize <= 64 else { break }
            let (recordsBytes, mulOv) = numRecords.multipliedReportingOverflow(by: recordSize)
            let (bodyEnd, addOv) = cursor.addingReportingOverflow(16)
            guard !mulOv, !addOv, recordsBytes >= 0,
                  bodyEnd <= data.count,
                  recordsBytes <= data.count - bodyEnd else {
                break
            }
            let nextCursor = bodyEnd + recordsBytes
            let descVM = sectionVMAddress &+ UInt64(cursor)

            let conformingTypeName: String? = confRel != 0
                ? resolveSwiftMangledTypeReference(at: addSigned(descVM, offset: confRel), reader: reader, vmMap: vmMap, fixups: fixups)
                : nil
            let protocolName: String? = protoRel != 0
                ? resolveSwiftMangledTypeReference(at: addSigned(descVM &+ 4, offset: protoRel), reader: reader, vmMap: vmMap, fixups: fixups)
                : nil

            var mappings: [String: String] = [:]
            let cappedRecords = min(numRecords, maxAssocRecordsPerDescriptor)
            for r in 0..<cappedRecords {
                if Task.isCancelled { break }
                let recOff = bodyEnd + r * recordSize
                let recVM = sectionVMAddress &+ UInt64(recOff)
                guard let nameRel = data.lcReadInt32(at: recOff),
                      let subTypeRel = data.lcReadInt32(at: recOff + 4),
                      nameRel != 0 else {
                    continue
                }
                let nameVM = addSigned(recVM, offset: nameRel)
                guard let nameOff = vmMap.fileOffset(forVMAddress: nameVM),
                      let assocName = try? reader.readCString(offset: nameOff, maxLength: 256),
                      !assocName.isEmpty, isPrintableIdentifier(assocName) else {
                    continue
                }

                let subTypeName: String
                if subTypeRel != 0,
                   let resolved = resolveSwiftMangledTypeReference(
                       at: addSigned(recVM &+ 4, offset: subTypeRel),
                       reader: reader,
                       vmMap: vmMap,
                       fixups: fixups
                   ),
                   !resolved.isEmpty {
                    subTypeName = resolved
                } else {
                    subTypeName = "Any"
                }
                mappings[assocName] = subTypeName
            }

            if let conformingTypeName, !conformingTypeName.isEmpty,
               let protocolName, !protocolName.isEmpty,
               !mappings.isEmpty {
                results.append(LCSwiftAssociatedTypeInfo(
                    conformingTypeName: conformingTypeName,
                    protocolName: protocolName,
                    mappings: mappings,
                    vmAddress: descVM
                ))
            }

            cursor = nextCursor
        }
    }

    private static func readContextDescriptorQualifiedName(
        at descVM: UInt64,
        preloadedHeader: Data? = nil,
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        fixups: LCMachOChainedFixupsDecoder
    ) -> String? {
        let data: Data
        if let preloadedHeader, preloadedHeader.count >= 12 {
            data = preloadedHeader
        } else {
            guard let off = vmMap.fileOffset(forVMAddress: descVM),
                  let read = try? reader.readData(offset: off, count: 12) else {
                return nil
            }
            data = read
        }

        let flags = data.lcReadUInt32(at: 0) ?? 0
        let kindBits = flags & 0x1F
        // Module (0), Protocol (3), Class (16), Struct (17), Enum (18)
        guard kindBits == 0 || kindBits == 3 || kindBits == 16 || kindBits == 17 || kindBits == 18 else {
            return nil
        }

        guard let nameRel = data.lcReadInt32(at: 8), nameRel != 0 else { return nil }
        let nameVM = addSigned(descVM &+ 8, offset: nameRel)
        guard let nameOff = vmMap.fileOffset(forVMAddress: nameVM),
              let rawName = try? reader.readCString(offset: nameOff, maxLength: 256),
              !rawName.isEmpty,
              isPrintableIdentifier(rawName) else {
            return nil
        }

        var qualifiedParts = [rawName]
        if kindBits == 0 {
            return rawName
        }

        // Resolve parent chain (up to 4 levels) for qualified names like Module.Outer.Inner
        var currentParentBase = descVM &+ 4
        var currentParentRel = data.lcReadInt32(at: 4) ?? 0
        for _ in 0..<4 {
            guard currentParentRel != 0 else { break }
            // TargetRelativeContextPointer uses bit 0 to indicate an indirect pointer
            let isIndirect = (currentParentRel & 1) != 0
            let alignedRel = currentParentRel & ~1
            let rawParentVM = addSigned(currentParentBase, offset: alignedRel)
            let parentVM: UInt64
            if isIndirect {
                guard let ptrOff = vmMap.fileOffset(forVMAddress: rawParentVM),
                      let rawPtr = try? reader.readUInt64(offset: ptrOff) else {
                    break
                }
                switch fixups.resolvePointer(rawValue: rawPtr, atVMAddress: rawParentVM) {
                case let .bind(sym):
                    let cleaned = cleanDescriptorSymbolName(sym)
                    if !cleaned.isEmpty {
                        qualifiedParts.insert(cleaned, at: 0)
                    }
                    return qualifiedParts.joined(separator: ".")
                case let .rebase(vm), let .raw(vm):
                    parentVM = vm
                case .null:
                    return qualifiedParts.joined(separator: ".")
                }
            } else {
                parentVM = rawParentVM
            }
            guard let pOff = vmMap.fileOffset(forVMAddress: parentVM),
                  let pData = try? reader.readData(offset: pOff, count: 12) else {
                break
            }
            let pFlags = pData.lcReadUInt32(at: 0) ?? 0
            let pKind = pFlags & 0x1F
            // Module (0), Protocol (3), Class (16), Struct (17), Enum (18)
            guard pKind == 0 || pKind == 3 || pKind == 16 || pKind == 17 || pKind == 18 else { break }
            if let pNameRel = pData.lcReadInt32(at: 8), pNameRel != 0 {
                let pNameVM = addSigned(parentVM &+ 8, offset: pNameRel)
                if let pNameOff = vmMap.fileOffset(forVMAddress: pNameVM),
                   let pName = try? reader.readCString(offset: pNameOff, maxLength: 128),
                   !pName.isEmpty, isPrintableIdentifier(pName) {
                    qualifiedParts.insert(pName, at: 0)
                }
            }
            if pKind == 0 { break } // Reached module root
            currentParentBase = parentVM &+ 4
            currentParentRel = pData.lcReadInt32(at: 4) ?? 0
        }

        return qualifiedParts.joined(separator: ".")
    }

    private static func resolveIndirectContextDescriptorName(
        at ptrVM: UInt64,
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        fixups: LCMachOChainedFixupsDecoder
    ) -> String? {
        guard let ptrOff = vmMap.fileOffset(forVMAddress: ptrVM),
              let rawPtr = try? reader.readUInt64(offset: ptrOff) else {
            return nil
        }
        switch fixups.resolvePointer(rawValue: rawPtr, atVMAddress: ptrVM) {
        case .null:
            return nil
        case let .bind(symbolName):
            let cleaned = cleanDescriptorSymbolName(symbolName)
            return cleaned.isEmpty ? nil : cleaned
        case let .rebase(descVM), let .raw(descVM):
            return readContextDescriptorQualifiedName(at: descVM, reader: reader, vmMap: vmMap, fixups: fixups)
        }
    }

    private static func resolveIndirectObjCClassName(
        at ptrVM: UInt64,
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        fixups: LCMachOChainedFixupsDecoder
    ) -> String? {
        guard let ptrOff = vmMap.fileOffset(forVMAddress: ptrVM),
              let rawPtr = try? reader.readUInt64(offset: ptrOff) else {
            return nil
        }
        switch fixups.resolvePointer(rawValue: rawPtr, atVMAddress: ptrVM) {
        case .null:
            return nil
        case let .bind(symbolName):
            let cleaned = cleanObjCClassSymbolName(symbolName)
            return cleaned.isEmpty ? nil : LCDemangler.demangleIfNeeded(cleaned)
        case let .rebase(classVM), let .raw(classVM):
            guard let classOff = vmMap.fileOffset(forVMAddress: classVM),
                  let classData = try? reader.readData(offset: classOff, count: 40) else {
                return nil
            }
            let bits = (classData.lcReadUInt64(at: 32) ?? 0) & ~UInt64(0x7)
            guard let resolvedRoVM = fixups.resolvePointer(rawValue: bits, atVMAddress: classVM &+ 32).vmAddress,
                  let roOff = vmMap.fileOffset(forVMAddress: resolvedRoVM & fastDataMask64),
                  let nameRaw = try? reader.readUInt64(offset: roOff + 24) else {
                return nil
            }
            let roVM = resolvedRoVM & fastDataMask64
            guard let nameVM = fixups.resolvePointer(rawValue: nameRaw, atVMAddress: roVM &+ 24).vmAddress,
                  let nameOff = vmMap.fileOffset(forVMAddress: nameVM),
                  let rawName = try? reader.readCString(offset: nameOff, maxLength: 256),
                  !rawName.isEmpty, isPrintableIdentifier(rawName) else {
                return nil
            }
            return LCDemangler.demangleIfNeeded(rawName)
        }
    }

    private static func cleanDescriptorSymbolName(_ rawSymbol: String) -> String {
        let demangled = LCDemangler.demangleIfNeeded(rawSymbol)
        let prefixes = [
            "protocol descriptor for ",
            "nominal type descriptor for ",
            "type metadata for ",
            "protocol conformance descriptor for ",
            "ObjC metadata update function for ",
            "_OBJC_CLASS_$_",
            "OBJC_CLASS_$_",
            "_OBJC_PROTOCOL_$_",
            "OBJC_PROTOCOL_$_"
        ]
        for prefix in prefixes {
            if demangled.hasPrefix(prefix) {
                return String(demangled.dropFirst(prefix.count))
            }
        }
        return demangled
    }

    private static func cleanObjCClassSymbolName(_ symbolName: String) -> String {
        for prefix in ["_OBJC_CLASS_$_", "OBJC_CLASS_$_", "_OBJC_METACLASS_$_", "OBJC_METACLASS_$_"] {
            if symbolName.hasPrefix(prefix) {
                return String(symbolName.dropFirst(prefix.count))
            }
        }
        return symbolName.hasPrefix("_") ? String(symbolName.dropFirst()) : symbolName
    }

    private static func parseFieldDescriptor(
        at fieldDescVM: UInt64,
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        fixups: LCMachOChainedFixupsDecoder
    ) -> [LCSwiftFieldInfo] {
        // FieldDescriptor:
        // 0: mangledTypeName (s32), 4: superclass (s32), 8: kind (u16),
        // 10: fieldRecordSize (u16), 12: numFields (u32)
        guard let off = vmMap.fileOffset(forVMAddress: fieldDescVM),
              let header = try? reader.readData(offset: off, count: 16) else {
            return []
        }
        let recordSize = Int(header.lcReadUInt16(at: 10) ?? 12)
        let numFields = Int(min(header.lcReadUInt32(at: 12) ?? 0, UInt32(maxFieldsPerType)))
        guard recordSize >= 12, numFields > 0,
              numFields * recordSize <= LCBoundedFileReader.maxSingleReadBytes,
              let records = try? reader.readData(offset: off + 16, count: numFields * recordSize) else {
            return []
        }

        var result: [LCSwiftFieldInfo] = []
        result.reserveCapacity(numFields)
        for idx in 0..<numFields {
            let recOff = idx * recordSize
            let recVM = fieldDescVM &+ 16 &+ UInt64(recOff)
            let flags = records.lcReadUInt32(at: recOff) ?? 0
            let typeNameRel = records.lcReadInt32(at: recOff + 4) ?? 0
            let fieldNameRel = records.lcReadInt32(at: recOff + 8) ?? 0

            guard fieldNameRel != 0 else { continue }
            let nameVM = addSigned(recVM &+ 8, offset: fieldNameRel)
            guard let nameFileOff = vmMap.fileOffset(forVMAddress: nameVM),
                  let fieldName = try? reader.readCString(offset: nameFileOff, maxLength: 256),
                  !fieldName.isEmpty else {
                continue
            }

            var typeDisplay = "Any"
            if typeNameRel != 0 {
                let typeVM = addSigned(recVM &+ 4, offset: typeNameRel)
                if let resolved = resolveSwiftMangledTypeReference(
                    at: typeVM,
                    reader: reader,
                    vmMap: vmMap,
                    fixups: fixups
                ), !resolved.isEmpty {
                    typeDisplay = resolved
                }
            }

            result.append(LCSwiftFieldInfo(
                name: fieldName,
                typeName: typeDisplay,
                isMutable: (flags & 0x2) != 0,
                isIndirect: (flags & 0x1) != 0
            ))
        }
        return result
    }

    private static func resolveSwiftMangledTypeReference(
        at typeVM: UInt64,
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        fixups: LCMachOChainedFixupsDecoder
    ) -> String? {
        guard let typeFileOff = vmMap.fileOffset(forVMAddress: typeVM),
              let rawBytes = try? reader.readUpTo(offset: typeFileOff, maxCount: 256),
              !rawBytes.isEmpty,
              let firstByte = rawBytes.first else {
            return nil
        }

        // Swift symbolic references start with 0x01..0x17 followed by a 4-byte relative offset.
        if firstByte >= 0x01 && firstByte <= 0x17 {
            guard let baseName = resolveSymbolicSwiftType(
                at: typeVM,
                bytes: rawBytes,
                reader: reader,
                vmMap: vmMap,
                fixups: fixups
            ) else {
                return "SwiftType"
            }
            // Check simple trailing Optional ("Sg") modifier after 5-byte symbolic reference
            if rawBytes.count >= 7,
               rawBytes[rawBytes.startIndex + 5] == UInt8(ascii: "S"),
               rawBytes[rawBytes.startIndex + 6] == UInt8(ascii: "g") {
                return "\(baseName)?"
            }
            return baseName
        }

        // Array of symbolic reference: "Say" + (0x01|0x02) + <4-byte rel>
        if rawBytes.count >= 8,
           rawBytes[rawBytes.startIndex] == UInt8(ascii: "S"),
           rawBytes[rawBytes.startIndex + 1] == UInt8(ascii: "a"),
           rawBytes[rawBytes.startIndex + 2] == UInt8(ascii: "y") {
            let symTag = rawBytes[rawBytes.startIndex + 3]
            if symTag == 0x01 || symTag == 0x02 {
                let subData = Data(rawBytes[(rawBytes.startIndex + 3)...])
                if let elemName = resolveSymbolicSwiftType(
                    at: typeVM &+ 3,
                    bytes: subData,
                    reader: reader,
                    vmMap: vmMap,
                    fixups: fixups
                ) {
                    return "[\(elemName)]"
                }
            }
        }

        if let zeroIdx = rawBytes.firstIndex(of: 0) {
            let slice = rawBytes[..<zeroIdx]
            if !slice.isEmpty,
               slice.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }),
               let rawMangled = String(data: slice, encoding: .ascii),
               !rawMangled.isEmpty {
                return demangleSwiftTypeString(rawMangled)
            }
        }
        return nil
    }

    private static func demangleSwiftTypeString(_ rawMangled: String) -> String {
        if rawMangled.hasPrefix("$s") || rawMangled.hasPrefix("$S") {
            let direct = LCDemangler.demangleIfNeeded(rawMangled)
            if direct != rawMangled { return direct }
            let withD = rawMangled + "D"
            let demD = LCDemangler.demangleIfNeeded(withD)
            if demD != withD { return demD }
            return rawMangled
        }
        let candidateD = "$s" + rawMangled + "D"
        let demD = LCDemangler.demangleIfNeeded(candidateD)
        if demD != candidateD { return demD }
        let candidateRaw = "$s" + rawMangled
        let demRaw = LCDemangler.demangleIfNeeded(candidateRaw)
        if demRaw != candidateRaw { return demRaw }
        return rawMangled
    }

    private static func resolveSymbolicSwiftType(
        at typeVM: UInt64,
        bytes: Data,
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        fixups: LCMachOChainedFixupsDecoder
    ) -> String? {
        guard bytes.count >= 5, let kind = bytes.first, (kind == 0x01 || kind == 0x02),
              let rel = bytes.lcReadInt32(at: 1) else {
            return nil
        }
        let targetVM = addSigned(typeVM &+ 1, offset: rel)
        if kind == 0x02 {
            return resolveIndirectContextDescriptorName(at: targetVM, reader: reader, vmMap: vmMap, fixups: fixups)
        }
        return readContextDescriptorQualifiedName(at: targetVM, reader: reader, vmMap: vmMap, fixups: fixups)
    }

    private static func addSigned(_ base: UInt64, offset: Int32) -> UInt64 {
        let delta = Int64(offset)
        return delta >= 0 ? (base &+ UInt64(delta)) : (base &- UInt64(-delta))
    }

    private static func isPrintableIdentifier(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
    }
}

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
