//
//  LCARM64Disassembler.swift
//  LiveContainerSwiftUI
//
//  Pure-Swift 6 AArch64 (ARM64 / ARM64e) instruction disassembler and
//  symbolic/string annotation engine for Mach-O slices. Zero external
//  dependencies (AGPL-3.0 compatible).
//

import Foundation

/// A single decoded ARM64 instruction with optional symbolic/string annotation.
struct LCARM64Instruction: Identifiable, Hashable, Sendable {
    let address: UInt64
    let fileOffset: UInt64
    let rawWord: UInt32
    let mnemonic: String
    let operands: String
    let annotation: String?
    let branchTarget: UInt64?

    var id: UInt64 { address }

    var formattedLine: String {
        let b0 = rawWord & 0xFF
        let b1 = (rawWord >> 8) & 0xFF
        let b2 = (rawWord >> 16) & 0xFF
        let b3 = (rawWord >> 24) & 0xFF
        let insnText = operands.isEmpty ? mnemonic : "\(mnemonic) \(operands)"
        let addrStr = String(format: "0x%09llx", address)
        let bytesStr = String(format: "%02x %02x %02x %02x", b0, b1, b2, b3)
        if let annotation, !annotation.isEmpty {
            return "\(addrStr): \(bytesStr)   \(insnText) ; \(annotation)"
        }
        return "\(addrStr): \(bytesStr)   \(insnText)"
    }
}

/// Bounded ARM64 disassembly output for an address range or Mach-O function.
struct LCARM64DisassemblyResult: Sendable {
    let startAddress: UInt64
    let endAddress: UInt64
    let functionName: String?
    let instructions: [LCARM64Instruction]
    let truncated: Bool
}

/// Pure-Swift AArch64 instruction decoder and symbolically-annotated range disassembler.
enum LCARM64Disassembler {
    static let conditionCodes: [String] = [
        "eq", "ne", "hs", "lo", "mi", "pl", "vs", "vc",
        "hi", "ls", "ge", "lt", "gt", "le", "al", "nv"
    ]

    static let shiftNames: [String] = ["lsl", "lsr", "asr", "ror"]

    static let extendNames: [String] = [
        "uxtb", "uxth", "uxtw", "uxtx",
        "sxtb", "sxth", "sxtw", "sxtx"
    ]

    static let barrierDomains: [UInt32: String] = [
        0x1: "oshld", 0x2: "oshst", 0x3: "osh",
        0x5: "nshld", 0x6: "nshst", 0x7: "nsh",
        0x9: "ishld", 0xA: "ishst", 0xB: "ish",
        0xD: "ld", 0xE: "st", 0xF: "sy"
    ]

    // MARK: - Public Single-Instruction APIs

    static func decodeInstruction(
        _ insn: UInt32,
        pc: UInt64
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?) {
        // 1. Exact system hints, PAC hints, BTI, and common zero-operand instructions
        if let exact = decodeExactInstruction(insn) {
            return exact
        }

        // 2. Branches, Exception Generation, System Instructions (bits 28..26 == 101)
        let op0 = (insn >> 25) & 0xF
        if op0 == 0b1010 || op0 == 0b1011 {
            if let decoded = decodeBranchExceptionSystem(insn, pc: pc) {
                return decoded
            }
        }

        // 3. Data Processing - Immediate (bits 28..26 == 100)
        if op0 == 0b1000 || op0 == 0b1001 {
            if let decoded = decodeDataProcessingImmediate(insn, pc: pc) {
                return decoded
            }
        }

        // 4. Loads and Stores (bit 27 == 1, bit 25 == 0 -> op0 in {0100, 0110, 1100, 1110})
        if (op0 & 0b0101) == 0b0100 {
            if let decoded = decodeLoadStore(insn, pc: pc) {
                return decoded
            }
        }

        // 5. Data Processing - Register (bits 27..25 == 101 -> op0 in {0101, 1101})
        if op0 == 0b0101 || op0 == 0b1101 {
            if let decoded = decodeDataProcessingRegister(insn) {
                return decoded
            }
        }

        // 6. Data Processing - Scalar Floating-Point & Basic SIMD (bits 27..25 == 111 -> op0 in {0111, 1111})
        if op0 == 0b0111 || op0 == 0b1111 {
            if let decoded = decodeFloatingPointAndSIMD(insn) {
                return decoded
            }
        }

        return (".long", String(format: "0x%08x", insn), nil)
    }

    static func disassembleInstruction(_ insn: UInt32, pc: UInt64) -> String {
        let decoded = decodeInstruction(insn, pc: pc)
        return decoded.operands.isEmpty ? decoded.mnemonic : "\(decoded.mnemonic) \(decoded.operands)"
    }

    // MARK: - Public Range & Function Disassembly APIs

    static func disassembleRange(
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        startAddress: UInt64,
        maxInstructions: Int = 256,
        endAddress: UInt64? = nil,
        symbolMap: [UInt64: String] = [:],
        stringMap: [UInt64: String] = [:]
    ) throws -> LCARM64DisassemblyResult {
        let clampedMax = max(1, min(maxInstructions, 4096))
        let alignedStart = startAddress & ~UInt64(0x3)

        guard let startFileOffset = vmMap.fileOffset(forVMAddress: alignedStart) else {
            return LCARM64DisassemblyResult(
                startAddress: alignedStart,
                endAddress: alignedStart,
                functionName: symbolMap[alignedStart] ?? symbolMap[startAddress],
                instructions: [],
                truncated: false
            )
        }

        // Clamp readable span to the containing segment/section and optional endAddress
        let containingSeg = vmMap.segments.first { alignedStart >= $0.vmStart && alignedStart < $0.vmEnd }
        let segFileBackedEnd: UInt64 = containingSeg.map { seg in
            let (end, ov) = seg.vmStart.addingReportingOverflow(seg.fileSize)
            return ov ? seg.vmEnd : min(seg.vmEnd, end)
        } ?? (alignedStart &+ UInt64(clampedMax) * 4)

        let effectiveEndVM: UInt64
        if let endAddress, endAddress > alignedStart {
            effectiveEndVM = min(endAddress, segFileBackedEnd)
        } else {
            effectiveEndVM = segFileBackedEnd
        }

        let maxBytesAvailable = effectiveEndVM > alignedStart ? effectiveEndVM - alignedStart : 0
        let totalInstructionsAvailable = Int(min(maxBytesAvailable / 4, UInt64(Int.max)))
        let instructionsToRead = min(clampedMax, totalInstructionsAvailable)
        let truncated = totalInstructionsAvailable > clampedMax

        guard instructionsToRead > 0 else {
            return LCARM64DisassemblyResult(
                startAddress: alignedStart,
                endAddress: alignedStart,
                functionName: symbolMap[alignedStart] ?? symbolMap[startAddress],
                instructions: [],
                truncated: false
            )
        }

        let byteCount = instructionsToRead * 4
        let rawBytes = try reader.readData(offset: startFileOffset, count: byteCount)

        var instructions: [LCARM64Instruction] = []
        instructions.reserveCapacity(instructionsToRead)

        // Track per-register ADRP page bases (x0..x30) for symbolic/string annotation
        var adrpPages = [UInt64?](repeating: nil, count: 31)
        var probeCache: [UInt64: String] = [:]

        for idx in 0..<instructionsToRead {
            if Task.isCancelled { break }
            let offsetInBuf = idx * 4
            guard let word = rawBytes.lcReadUInt32(at: offsetInBuf) else { break }
            let pc = alignedStart &+ UInt64(offsetInBuf)
            let fileOff = startFileOffset &+ UInt64(offsetInBuf)
            let decoded = decodeInstruction(word, pc: pc)

            var annotation: String? = nil

            // 1. Annotate branch targets from symbolMap
            if let target = decoded.branchTarget {
                if let sym = symbolMap[target] {
                    annotation = sym
                } else if let stubSym = resolveStubAnnotation(
                    at: target,
                    reader: reader,
                    vmMap: vmMap,
                    symbolMap: symbolMap,
                    probeCache: &probeCache
                ) {
                    annotation = stubSym
                }
            }

            // 2. Track ADRP and resolve ADRP+ADD / ADRP+LDR / ADR / LDR-literal
            if (word & 0x9F000000) == 0x90000000 {
                // ADRP xd, page
                let rd = Int(word & 0x1F)
                let imm21 = (UInt64((word >> 5) & 0x7FFFF) << 2) | UInt64((word >> 29) & 0x3)
                let delta = signExtend(imm21, bits: 21) << 12
                let page = UInt64(bitPattern: Int64(bitPattern: pc & ~UInt64(0xFFF)) &+ delta)
                if rd < 31 {
                    adrpPages[rd] = page
                }
            } else if (word & 0x9F000000) == 0x10000000 {
                // ADR xd, target
                let rd = Int(word & 0x1F)
                let imm21 = (UInt64((word >> 5) & 0x7FFFF) << 2) | UInt64((word >> 29) & 0x3)
                let delta = signExtend(imm21, bits: 21)
                let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
                if rd < 31 { adrpPages[rd] = nil }
                annotation = resolveAddressAnnotation(
                    target,
                    dereferencePointer: false,
                    reader: reader,
                    vmMap: vmMap,
                    symbolMap: symbolMap,
                    stringMap: stringMap,
                    probeCache: &probeCache
                )
            } else if (word & 0xFF800000) == 0x91000000 {
                // ADD (64-bit immediate) — potential ADRP + ADD pair
                let rn = Int((word >> 5) & 0x1F)
                let rd = Int(word & 0x1F)
                let shift = ((word >> 22) & 0x1) == 1 ? 12 : 0
                let imm = UInt64(((word >> 10) & 0xFFF) << shift)
                if rn < 31, let page = adrpPages[rn] {
                    let resolved = page &+ imm
                    annotation = resolveAddressAnnotation(
                        resolved,
                        dereferencePointer: false,
                        reader: reader,
                        vmMap: vmMap,
                        symbolMap: symbolMap,
                        stringMap: stringMap,
                        probeCache: &probeCache
                    ) ?? String(format: "0x%llx", resolved)
                }
                if rd < 31 { adrpPages[rd] = nil }
            } else if (word & 0x3B000000) == 0x39000000 {
                // LDR / STR unsigned immediate — potential ADRP + LDR/STR pair
                let rn = Int((word >> 5) & 0x1F)
                let rt = Int(word & 0x1F)
                let isSIMD = ((word >> 26) & 1) != 0
                let size = (word >> 30) & 3
                let opc = (word >> 22) & 3
                let scale: UInt32 = (isSIMD && size == 0 && (opc & 2) != 0) ? 4 : size
                let imm = UInt64(((word >> 10) & 0xFFF) << scale)
                let isLoad = isSIMD ? ((opc & 1) != 0) : (opc != 0)
                if rn < 31, let page = adrpPages[rn] {
                    let resolved = page &+ imm
                    annotation = resolveAddressAnnotation(
                        resolved,
                        dereferencePointer: true,
                        reader: reader,
                        vmMap: vmMap,
                        symbolMap: symbolMap,
                        stringMap: stringMap,
                        probeCache: &probeCache
                    ) ?? String(format: "0x%llx", resolved)
                }
                if !isSIMD && isLoad && rt < 31 {
                    adrpPages[rt] = nil
                }
            } else if (word & 0x3B000000) == 0x18000000 {
                // LDR literal
                let rt = Int(word & 0x1F)
                let isSIMD = ((word >> 26) & 1) != 0
                let delta = signExtend(UInt64((word >> 5) & 0x7FFFF), bits: 19) << 2
                let literalVM = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
                annotation = resolveAddressAnnotation(
                    literalVM,
                    dereferencePointer: true,
                    reader: reader,
                    vmMap: vmMap,
                    symbolMap: symbolMap,
                    stringMap: stringMap,
                    probeCache: &probeCache
                )
                if !isSIMD && rt < 31 {
                    adrpPages[rt] = nil
                }
            } else if (word & 0xFC000000) == 0x94000000
                        || (word & 0xFFFFFC1F) == 0xD63F0000
                        || (word & 0xFFFFFC1F) == 0xD63F081F
                        || (word & 0xFFFFFC1F) == 0xD63F0C1F
                        || (word & 0xFFFFFC00) == 0xD73F0800
                        || (word & 0xFFFFFC00) == 0xD73F0C00 {
                // BL / BLR / BLRAA* clobbers caller-saved registers x0..x18
                for r in 0...18 { adrpPages[r] = nil }
            } else if word == 0xD65F03C0 || word == 0xD65F0BFF || word == 0xD65F0FFF
                        || (word & 0xFC000000) == 0x14000000 {
                // RET / unconditional B resets basic block tracking
                for r in 0..<31 { adrpPages[r] = nil }
            } else if let written = destinationGPR(for: word) {
                if written.0 < 31 { adrpPages[written.0] = nil }
                if let second = written.1, second < 31 { adrpPages[second] = nil }
            }

            instructions.append(LCARM64Instruction(
                address: pc,
                fileOffset: fileOff,
                rawWord: word,
                mnemonic: decoded.mnemonic,
                operands: decoded.operands,
                annotation: annotation,
                branchTarget: decoded.branchTarget
            ))
        }

        let computedEnd = instructions.last.map { $0.address &+ 4 } ?? alignedStart
        return LCARM64DisassemblyResult(
            startAddress: alignedStart,
            endAddress: computedEnd,
            functionName: symbolMap[alignedStart] ?? symbolMap[startAddress],
            instructions: instructions,
            truncated: truncated
        )
    }

    static func disassembleFunction(
        context: LCMachOParsedSliceContext,
        rootURL: URL,
        needsSecurityScope: Bool,
        targetAddress: UInt64,
        functionStarts: [LCMachOFunctionStart] = [],
        symbolMap: [UInt64: String] = [:],
        stringMap: [UInt64: String] = [:],
        maxInstructions: Int = 512
    ) throws -> LCARM64DisassemblyResult {
        if context.overview.header.isEncrypted {
            throw LCMachOInspectorError.encryptedBinaryCannotDump
        }
        guard context.overview.selectedSlice.is64Bit, !context.overview.selectedSlice.isByteSwapped else {
            throw LCMachOInspectorError.unsupportedArchitecture(context.overview.selectedSlice.architectureName)
        }

        return try LCFileExplorerService.withSecurityScope(rootURL: rootURL, needsSecurityScope: needsSecurityScope) {
            let reader = try LCBoundedFileReader(url: context.overview.fileURL)
            let vmMap = context.vmMap
            let alignedTarget = targetAddress & ~UInt64(0x3)

            // Locate enclosing function via binary search over functionStarts
            var funcStart = alignedTarget
            var funcEnd: UInt64? = nil

            if !functionStarts.isEmpty {
                let sorted = isSortedByStart(functionStarts)
                    ? functionStarts
                    : functionStarts.sorted { $0.startAddress < $1.startAddress }
                if let enclosing = findEnclosingFunction(for: alignedTarget, in: sorted) {
                    funcStart = enclosing.startAddress
                    funcEnd = enclosing.endAddress
                    // If target is deep inside a giant function beyond maxInstructions, center around target
                    let offsetInsns = alignedTarget >= funcStart ? (alignedTarget - funcStart) / 4 : 0
                    if offsetInsns >= UInt64(max(1, maxInstructions)) {
                        let back = min(offsetInsns, UInt64(max(1, maxInstructions) / 4))
                        funcStart = alignedTarget &- (back * 4)
                    }
                }
            }

            // Clamp endAddress to containing section if known
            if funcEnd == nil,
               let sec = vmMap.sections.first(where: { s in
                   let (sEnd, ov) = s.vmAddress.addingReportingOverflow(s.size)
                   return !ov && funcStart >= s.vmAddress && funcStart < sEnd
               }) {
                let (sEnd, ov) = sec.vmAddress.addingReportingOverflow(sec.size)
                if !ov { funcEnd = sEnd }
            }

            let rawResult = try disassembleRange(
                reader: reader,
                vmMap: vmMap,
                startAddress: funcStart,
                maxInstructions: maxInstructions,
                endAddress: funcEnd,
                symbolMap: symbolMap,
                stringMap: stringMap
            )

            let resolvedName = rawResult.functionName
                ?? symbolMap[funcStart]
                ?? symbolMap[alignedTarget]
                ?? symbolMap[targetAddress]

            return LCARM64DisassemblyResult(
                startAddress: rawResult.startAddress,
                endAddress: rawResult.endAddress,
                functionName: resolvedName,
                instructions: rawResult.instructions,
                truncated: rawResult.truncated
            )
        }
    }

    // MARK: - Symbolic & Section Annotation Helpers

    private static func resolveAddressAnnotation(
        _ address: UInt64,
        dereferencePointer: Bool,
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        symbolMap: [UInt64: String],
        stringMap: [UInt64: String],
        probeCache: inout [UInt64: String]
    ) -> String? {
        if let str = stringMap[address] {
            return formatQuotedString(str)
        }
        if let sym = symbolMap[address] {
            return sym
        }
        let cacheKey = dereferencePointer ? (address | 0x8000_0000_0000_0000) : address
        if let cached = probeCache[cacheKey] {
            return cached.isEmpty ? nil : cached
        }

        var resolvedNote: String? = nil

        if let sec = vmMap.sections.first(where: { s in
            let (end, ov) = s.vmAddress.addingReportingOverflow(s.size)
            return !ov && address >= s.vmAddress && address < end
        }) {
            switch sec.sectionName {
            case "__cstring", "__objc_methname", "__objc_classname", "__objc_methtype":
                if let fileOff = vmMap.fileOffset(forVMAddress: address),
                   let cstr = try? reader.readCString(offset: fileOff, maxLength: 160),
                   !cstr.isEmpty,
                   isPrintableASCIIOrUTF8(cstr) {
                    if sec.sectionName == "__objc_methname" {
                        resolvedNote = "@selector(\(cstr))"
                    } else {
                        resolvedNote = formatQuotedString(cstr)
                    }
                }

            case "__cfstring":
                // 64-bit CFConstantString: offset +16 is dataPtr, +24 is length
                if let ptrOff = vmMap.fileOffset(forVMAddress: address &+ 16),
                   let rawDataPtr = try? reader.readUInt64(offset: ptrOff) {
                    let targetVM = stripPointerTags(rawDataPtr, vmMap: vmMap)
                    if let str = stringMap[targetVM] {
                        resolvedNote = "@\(formatQuotedString(str))"
                    } else if let strOff = vmMap.fileOffset(forVMAddress: targetVM),
                              let cstr = try? reader.readCString(offset: strOff, maxLength: 160),
                              !cstr.isEmpty,
                              isPrintableASCIIOrUTF8(cstr) {
                        resolvedNote = "@\(formatQuotedString(cstr))"
                    }
                }

            case "__objc_selrefs":
                if dereferencePointer,
                   let slotOff = vmMap.fileOffset(forVMAddress: address),
                   let rawPtr = try? reader.readUInt64(offset: slotOff) {
                    let selVM = stripPointerTags(rawPtr, vmMap: vmMap)
                    if let selOff = vmMap.fileOffset(forVMAddress: selVM),
                       let selStr = try? reader.readCString(offset: selOff, maxLength: 160),
                       !selStr.isEmpty,
                       isPrintableASCIIOrUTF8(selStr) {
                        resolvedNote = "@selector(\(selStr))"
                    }
                }

            case "__objc_classrefs", "__objc_superrefs":
                if dereferencePointer,
                   let slotOff = vmMap.fileOffset(forVMAddress: address),
                   let rawPtr = try? reader.readUInt64(offset: slotOff) {
                    let clsVM = stripPointerTags(rawPtr, vmMap: vmMap)
                    if let sym = symbolMap[clsVM] {
                        resolvedNote = "classRef \(sym)"
                    } else if let clsName = readObjCClassName(at: clsVM, reader: reader, vmMap: vmMap) {
                        resolvedNote = "classRef \(clsName)"
                    } else {
                        resolvedNote = "\(sec.sectionName) \(String(format: "0x%llx", address))"
                    }
                }

            case "__got", "__la_symbol_ptr", "__nl_symbol_ptr", "__auth_got", "__auth_ptr":
                if dereferencePointer,
                   let slotOff = vmMap.fileOffset(forVMAddress: address),
                   let rawPtr = try? reader.readUInt64(offset: slotOff) {
                    let targetVM = stripPointerTags(rawPtr, vmMap: vmMap)
                    if let sym = symbolMap[targetVM] {
                        resolvedNote = "\(sec.sectionName) -> \(sym)"
                    } else {
                        resolvedNote = "\(sec.sectionName) \(String(format: "0x%llx", address))"
                    }
                }

            default:
                break
            }
        }

        probeCache[cacheKey] = resolvedNote ?? ""
        return resolvedNote
    }

    private static func resolveStubAnnotation(
        at stubVM: UInt64,
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap,
        symbolMap: [UInt64: String],
        probeCache: inout [UInt64: String]
    ) -> String? {
        if let cached = probeCache[stubVM] {
            return cached.isEmpty ? nil : cached
        }
        guard let sec = vmMap.sections.first(where: { s in
            (s.sectionName == "__stubs" || s.sectionName == "__auth_stubs")
                && stubVM >= s.vmAddress
                && stubVM < (s.vmAddress &+ s.size)
        }),
        let fileOff = vmMap.fileOffset(forVMAddress: stubVM),
        let data = try? reader.readData(offset: fileOff, count: 12),
        let w0 = data.lcReadUInt32(at: 0),
        let w1 = data.lcReadUInt32(at: 4) else {
            return nil
        }

        // Standard ARM64 stub: adrp x16, page; ldr x16, [x16, #off]; br x16 (or add x16, x16, #off)
        guard (w0 & 0x9F000000) == 0x90000000 else { return nil }
        let imm21 = (UInt64((w0 >> 5) & 0x7FFFF) << 2) | UInt64((w0 >> 29) & 0x3)
        let delta = signExtend(imm21, bits: 21) << 12
        let page = UInt64(bitPattern: Int64(bitPattern: stubVM & ~UInt64(0xFFF)) &+ delta)

        let slotVM: UInt64?
        if (w1 & 0xFFC00000) == 0xF9400000 {
            let imm = UInt64(((w1 >> 10) & 0xFFF) * 8)
            slotVM = page &+ imm
        } else if (w1 & 0xFF800000) == 0x91000000 {
            let shift = ((w1 >> 22) & 1) == 1 ? 12 : 0
            let imm = UInt64(((w1 >> 10) & 0xFFF) << shift)
            slotVM = page &+ imm
        } else {
            slotVM = nil
        }

        if let slotVM, let sym = symbolMap[slotVM] {
            let note = "stub -> \(sym)"
            probeCache[stubVM] = note
            return note
        }
        let fallback = "\(sec.sectionName)@\(String(format: "0x%llx", stubVM))"
        probeCache[stubVM] = fallback
        return fallback
    }

    private static func readObjCClassName(
        at classVM: UInt64,
        reader: LCBoundedFileReader,
        vmMap: LCMachOVMMap
    ) -> String? {
        guard let clsOff = vmMap.fileOffset(forVMAddress: classVM),
              let clsData = try? reader.readData(offset: clsOff, count: 40),
              let rawBits = clsData.lcReadUInt64(at: 32) else {
            return nil
        }
        let roVM = stripPointerTags(rawBits, vmMap: vmMap) & 0x0000_7FFF_FFFF_FFF8
        guard let roOff = vmMap.fileOffset(forVMAddress: roVM),
              let namePtrRaw = try? reader.readUInt64(offset: roOff + 24) else {
            return nil
        }
        let nameVM = stripPointerTags(namePtrRaw, vmMap: vmMap)
        guard let nameOff = vmMap.fileOffset(forVMAddress: nameVM),
              let rawName = try? reader.readCString(offset: nameOff, maxLength: 160),
              !rawName.isEmpty,
              isPrintableASCIIOrUTF8(rawName) else {
            return nil
        }
        return LCDemangler.demangleIfNeeded(rawName)
    }

    private static func stripPointerTags(_ raw: UInt64, vmMap: LCMachOVMMap) -> UInt64 {
        if vmMap.contains(vmAddress: raw) { return raw }
        let masked47 = raw & 0x0000_7FFF_FFFF_FFFF
        if vmMap.contains(vmAddress: masked47) { return masked47 }
        // Handle dyld_chained_ptr_64_rebase / arm64e rebase target in low 36/43 bits
        let target36 = raw & 0x0000_000F_FFFF_FFFF
        if vmMap.contains(vmAddress: target36) { return target36 }
        let offset36 = vmMap.preferredLoadAddress &+ target36
        if vmMap.contains(vmAddress: offset36) { return offset36 }
        return masked47
    }

    private static func formatQuotedString(_ value: String) -> String {
        let trimmed = value.count > 72 ? String(value.prefix(72)) + "…" : value
        let escaped = trimmed
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }

    private static func isPrintableASCIIOrUTF8(_ s: String) -> Bool {
        s.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x20 && scalar.value != 0x7F) || scalar.value == 0x09 || scalar.value == 0x0A || scalar.value == 0x0D
        }
    }

    private static func isSortedByStart(_ items: [LCMachOFunctionStart]) -> Bool {
        guard items.count > 1 else { return true }
        for i in 1..<items.count {
            if items[i].startAddress < items[i - 1].startAddress { return false }
        }
        return true
    }

    private static func findEnclosingFunction(
        for address: UInt64,
        in sorted: [LCMachOFunctionStart]
    ) -> LCMachOFunctionStart? {
        var lo = 0
        var hi = sorted.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if sorted[mid].startAddress <= address {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let idx = lo - 1
        guard idx >= 0 else { return nil }
        let candidate = sorted[idx]
        if let end = candidate.endAddress, address >= end {
            return nil
        }
        return candidate
    }

    private static func destinationGPR(for insn: UInt32) -> (Int, Int?)? {
        let op0 = (insn >> 25) & 0xF
        if op0 == 0b1000 || op0 == 0b1001 {
            // Data processing immediate writes Rd in bits 4..0
            return (Int(insn & 0x1F), nil)
        }
        if op0 == 0b0101 || op0 == 0b1101 {
            // Data processing register writes Rd in bits 4..0 (except ccmp/ccmn)
            if (insn & 0x1FE00410) == 0x1A400000 { return nil }
            return (Int(insn & 0x1F), nil)
        }
        if (insn & 0x3A000000) == 0x28000000 {
            // LDP / LDNP / LDPSW (GPR): writes both Rt (bits 4..0) and Rt2 (bits 14..10)
            let isSIMD = ((insn >> 26) & 1) != 0
            let isLoad = ((insn >> 22) & 1) != 0
            if !isSIMD && isLoad {
                return (Int(insn & 0x1F), Int((insn >> 10) & 0x1F))
            }
        }
        if (insn & 0x3B000000) == 0x38000000 {
            // Unscaled / pre / post / reg-offset load (GPR)
            let isSIMD = ((insn >> 26) & 1) != 0
            let opc = (insn >> 22) & 3
            if !isSIMD && opc != 0 {
                return (Int(insn & 0x1F), nil)
            }
        }
        return nil
    }
}