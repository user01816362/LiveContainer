//
//  LCMachOSwiftParser.swift
//  LiveContainerSwiftUI
//
//  Swift 5+ metadata section reader (`__swift5_types`, `__swift5_protos`,
//  `__swift5_proto`, `__swift5_assocty`, `__swift5_fieldmd`).
//

import Foundation
import MachO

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
