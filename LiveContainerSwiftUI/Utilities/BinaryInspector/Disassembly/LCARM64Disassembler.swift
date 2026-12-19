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
    private static let conditionCodes: [String] = [
        "eq", "ne", "hs", "lo", "mi", "pl", "vs", "vc",
        "hi", "ls", "ge", "lt", "gt", "le", "al", "nv"
    ]

    private static let shiftNames: [String] = ["lsl", "lsr", "asr", "ror"]

    private static let extendNames: [String] = [
        "uxtb", "uxth", "uxtw", "uxtx",
        "sxtb", "sxth", "sxtw", "sxtx"
    ]

    private static let barrierDomains: [UInt32: String] = [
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

    // MARK: - Group 1: Exact System, Hints & PAC

    private static func decodeExactInstruction(
        _ insn: UInt32
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?)? {
        switch insn {
        case 0xD503201F: return ("nop", "", nil)
        case 0xD503203F: return ("yield", "", nil)
        case 0xD503205F: return ("wfe", "", nil)
        case 0xD503207F: return ("wfi", "", nil)
        case 0xD503209F: return ("sev", "", nil)
        case 0xD50320BF: return ("sevl", "", nil)
        case 0xD50320DF: return ("dgh", "", nil)
        case 0xD50320FF: return ("xpaclri", "", nil)
        case 0xD503211F: return ("pacia1716", "", nil)
        case 0xD503215F: return ("pacib1716", "", nil)
        case 0xD503219F: return ("autia1716", "", nil)
        case 0xD50321DF: return ("autib1716", "", nil)
        case 0xD503221F: return ("esb", "", nil)
        case 0xD503223F: return ("psb", "csync", nil)
        case 0xD503229F: return ("csdb", "", nil)
        case 0xD503231F: return ("paciaz", "", nil)
        case 0xD503233F: return ("paciasp", "", nil)
        case 0xD503235F: return ("pacibz", "", nil)
        case 0xD503237F: return ("pacibsp", "", nil)
        case 0xD503239F: return ("autiaz", "", nil)
        case 0xD50323BF: return ("autiasp", "", nil)
        case 0xD50323DF: return ("autibz", "", nil)
        case 0xD50323FF: return ("autibsp", "", nil)
        case 0xD503241F: return ("bti", "", nil)
        case 0xD503245F: return ("bti", "c", nil)
        case 0xD503249F: return ("bti", "j", nil)
        case 0xD50324DF: return ("bti", "jc", nil)
        case 0xD65F03C0: return ("ret", "", nil)
        case 0xD65F0BFF: return ("retaa", "", nil)
        case 0xD65F0FFF: return ("retab", "", nil)
        case 0xD69F03E0: return ("eret", "", nil)
        case 0xD6BF03E0: return ("drps", "", nil)
        default: return nil
        }
    }

    // MARK: - Group 2: Branches, Exceptions & System

    private static func decodeBranchExceptionSystem(
        _ insn: UInt32,
        pc: UInt64
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?)? {
        // Unconditional branch immediate: B / BL
        let top6 = insn & 0xFC000000
        if top6 == 0x14000000 || top6 == 0x94000000 {
            let mn = (top6 == 0x94000000) ? "bl" : "b"
            let delta = signExtend(UInt64(insn & 0x03FFFFFF), bits: 26) << 2
            let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
            return (mn, hexAddr(target), target)
        }

        // Conditional branch immediate: B.<cond>
        if (insn & 0xFF000010) == 0x54000000 {
            let cond = conditionCodes[Int(insn & 0xF)]
            let delta = signExtend(UInt64((insn >> 5) & 0x7FFFF), bits: 19) << 2
            let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
            return ("b.\(cond)", hexAddr(target), target)
        }

        // Compare and branch: CBZ / CBNZ
        let cbOp = insn & 0x7F000000
        if cbOp == 0x34000000 || cbOp == 0x35000000 {
            let is64 = (insn >> 31) != 0
            let mn = (cbOp == 0x35000000) ? "cbnz" : "cbz"
            let rt = insn & 0x1F
            let delta = signExtend(UInt64((insn >> 5) & 0x7FFFF), bits: 19) << 2
            let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
            let reg = is64 ? reg64(rt) : reg32(rt)
            return (mn, "\(reg), \(hexAddr(target))", target)
        }

        // Test bit and branch: TBZ / TBNZ
        if cbOp == 0x36000000 || cbOp == 0x37000000 {
            let mn = (cbOp == 0x37000000) ? "tbnz" : "tbz"
            let rt = insn & 0x1F
            let bit = ((insn >> 31) << 5) | ((insn >> 19) & 0x1F)
            let delta = signExtend(UInt64((insn >> 5) & 0x3FFF), bits: 14) << 2
            let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
            let reg = bit >= 32 ? reg64(rt) : reg32(rt)
            return (mn, "\(reg), #\(bit), \(hexAddr(target))", target)
        }

        // Unconditional branch register & PAC branches
        if (insn & 0xFE000000) == 0xD6000000 {
            let rn = (insn >> 5) & 0x1F
            let rm = insn & 0x1F
            switch insn & 0xFFFFFC1F {
            case 0xD61F0000: return ("br", reg64(rn), nil)
            case 0xD63F0000: return ("blr", reg64(rn), nil)
            case 0xD65F0000: return ("ret", reg64(rn), nil)
            case 0xD61F081F: return ("braaz", reg64(rn), nil)
            case 0xD61F0C1F: return ("brabz", reg64(rn), nil)
            case 0xD63F081F: return ("blraaz", reg64(rn), nil)
            case 0xD63F0C1F: return ("blrabz", reg64(rn), nil)
            default: break
            }
            switch insn & 0xFFFFFC00 {
            case 0xD71F0800: return ("braa", "\(reg64(rn)), \(reg64OrSP(rm))", nil)
            case 0xD71F0C00: return ("brab", "\(reg64(rn)), \(reg64OrSP(rm))", nil)
            case 0xD73F0800: return ("blraa", "\(reg64(rn)), \(reg64OrSP(rm))", nil)
            case 0xD73F0C00: return ("blrab", "\(reg64(rn)), \(reg64OrSP(rm))", nil)
            default: break
            }
        }

        // Exception generation: SVC / HVC / SMC / BRK / HLT
        if (insn & 0xFF000000) == 0xD4000000 {
            let imm16 = (insn >> 5) & 0xFFFF
            let opc = (insn >> 21) & 0x7
            let ll = insn & 0x3
            if opc == 0 && ll == 1 { return ("svc", String(format: "#0x%x", imm16), nil) }
            if opc == 0 && ll == 2 { return ("hvc", String(format: "#0x%x", imm16), nil) }
            if opc == 0 && ll == 3 { return ("smc", String(format: "#0x%x", imm16), nil) }
            if opc == 1 && ll == 0 { return ("brk", String(format: "#0x%x", imm16), nil) }
            if opc == 2 && ll == 0 { return ("hlt", String(format: "#0x%x", imm16), nil) }
        }

        // System instructions: HINT, barriers, MRS, MSR
        if (insn & 0xFFC00000) == 0xD5000000 {
            if (insn & 0xFFFFF01F) == 0xD503201F {
                let imm7 = (insn >> 5) & 0x7F
                return ("hint", String(format: "#0x%x", imm7), nil)
            }
            if (insn & 0xFFFFF01F) == 0xD503301F {
                let crm = (insn >> 8) & 0xF
                let op2 = (insn >> 5) & 0x7
                let dom = barrierDomains[crm] ?? String(format: "#0x%x", crm)
                switch op2 {
                case 2: return ("clrex", crm == 0xF ? "" : String(format: "#0x%x", crm), nil)
                case 4: return ("dsb", dom, nil)
                case 5: return ("dmb", dom, nil)
                case 6: return ("isb", crm == 0xF ? "" : dom, nil)
                default: break
                }
            }
            // MRS (L == 1: 0xD5300000) / MSR (L == 0: 0xD5100000)
            let isMRS = (insn & 0xFFF00000) == 0xD5300000
            let isMSR = (insn & 0xFFF00000) == 0xD5100000
            if isMRS || isMSR {
                let rt = insn & 0x1F
                let op0Sys = 2 + ((insn >> 19) & 1)
                let op1 = (insn >> 16) & 7
                let crn = (insn >> 12) & 0xF
                let crm = (insn >> 8) & 0xF
                let op2 = (insn >> 5) & 7
                let sysReg = formatSystemRegister(op0: op0Sys, op1: op1, crn: crn, crm: crm, op2: op2)
                if isMRS {
                    return ("mrs", "\(reg64(rt)), \(sysReg)", nil)
                } else {
                    return ("msr", "\(sysReg), \(reg64(rt))", nil)
                }
            }
        }

        return nil
    }

    // MARK: - Group 3: Data Processing - Immediate

    private static func decodeDataProcessingImmediate(
        _ insn: UInt32,
        pc: UInt64
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?)? {
        let op1 = (insn >> 23) & 0x7

        // PC-relative addressing: ADR / ADRP (op1 == 0b000 or 0b001)
        if op1 == 0b000 || op1 == 0b001 {
            let isPage = (insn >> 31) != 0
            let rd = insn & 0x1F
            let immlo = UInt64((insn >> 29) & 0x3)
            let immhi = UInt64((insn >> 5) & 0x7FFFF)
            let imm21 = (immhi << 2) | immlo
            if isPage {
                let delta = signExtend(imm21, bits: 21) << 12
                let pageBase = pc & ~UInt64(0xFFF)
                let target = UInt64(bitPattern: Int64(bitPattern: pageBase) &+ delta)
                return ("adrp", "\(reg64(rd)), \(hexAddr(target))", nil)
            } else {
                let delta = signExtend(imm21, bits: 21)
                let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
                return ("adr", "\(reg64(rd)), \(hexAddr(target))", nil)
            }
        }

        // Add/Subtract (immediate) (op1 == 0b010 or 0b011)
        if op1 == 0b010 || op1 == 0b011 {
            let is64 = (insn >> 31) != 0
            let isSub = ((insn >> 30) & 1) != 0
            let setsFlags = ((insn >> 29) & 1) != 0
            let shift = (insn >> 22) & 0x3
            guard shift <= 1 else { return nil }
            let rawImm = (insn >> 10) & 0xFFF
            let imm = shift == 1 ? (rawImm << 12) : rawImm
            let rn = (insn >> 5) & 0x1F
            let rd = insn & 0x1F
            let rnStr = is64 ? reg64OrSP(rn) : reg32OrWSP(rn)

            if setsFlags && rd == 31 {
                let mn = isSub ? "cmp" : "cmn"
                return (mn, "\(rnStr), \(String(format: "#0x%x", imm))", nil)
            }
            let rdStr = setsFlags
                ? (is64 ? reg64(rd) : reg32(rd))
                : (is64 ? reg64OrSP(rd) : reg32OrWSP(rd))
            // MOV (to/from SP) alias: ADD Rd, Rn, #0 when Rd == SP or Rn == SP
            if !isSub && !setsFlags && imm == 0 && (rd == 31 || rn == 31) {
                return ("mov", "\(rdStr), \(rnStr)", nil)
            }
            let mn = isSub ? (setsFlags ? "subs" : "sub") : (setsFlags ? "adds" : "add")
            return (mn, "\(rdStr), \(rnStr), \(String(format: "#0x%x", imm))", nil)
        }

        // Logical (immediate) (op1 == 0b100)
        if op1 == 0b100 {
            let is64 = (insn >> 31) != 0
            let opc = (insn >> 29) & 0x3
            let n = (insn >> 22) & 0x1
            let immr = (insn >> 16) & 0x3F
            let imms = (insn >> 10) & 0x3F
            let rn = (insn >> 5) & 0x1F
            let rd = insn & 0x1F

            guard let imm = decodeBitMasks(n: n, imms: imms, immr: immr, regSize: is64 ? 64 : 32) else {
                return nil
            }
            let immStr = String(format: "#0x%llx", imm)
            let rnStr = is64 ? reg64(rn) : reg32(rn)

            if opc == 3 && rd == 31 {
                return ("tst", "\(rnStr), \(immStr)", nil)
            }
            let rdStr = (opc == 3)
                ? (is64 ? reg64(rd) : reg32(rd))
                : (is64 ? reg64OrSP(rd) : reg32OrWSP(rd))
            if opc == 1 && rn == 31 {
                return ("mov", "\(rdStr), \(immStr)", nil)
            }
            let mn: String
            switch opc {
            case 0: mn = "and"
            case 1: mn = "orr"
            case 2: mn = "eor"
            default: mn = "ands"
            }
            return (mn, "\(rdStr), \(rnStr), \(immStr)", nil)
        }

        // Move Wide (immediate): MOVN / MOVZ / MOVK (op1 == 0b101)
        if op1 == 0b101 {
            let is64 = (insn >> 31) != 0
            let opc = (insn >> 29) & 0x3
            let hw = (insn >> 21) & 0x3
            if !is64 && hw >= 2 { return nil }
            let imm16 = (insn >> 5) & 0xFFFF
            let rd = insn & 0x1F
            let reg = is64 ? reg64(rd) : reg32(rd)
            let shift = hw * 16

            switch opc {
            case 0: // MOVN
                if shift == 0 && imm16 == 0 {
                    return ("mov", "\(reg), #-1", nil)
                }
                if !(imm16 == 0 && shift != 0) {
                    let inverted: Int64 = is64
                        ? Int64(bitPattern: ~(UInt64(imm16) << shift))
                        : Int64(Int32(bitPattern: ~(UInt32(imm16) << shift)))
                    if inverted < 0 && inverted > -0x10000 {
                        return ("mov", "\(reg), \(formatSignedImm(inverted))", nil)
                    }
                }
                let ops = shift == 0
                    ? String(format: "%@, #0x%x", reg, imm16)
                    : String(format: "%@, #0x%x, lsl #%u", reg, imm16, shift)
                return ("movn", ops, nil)

            case 2: // MOVZ
                if shift == 0 {
                    return ("mov", String(format: "%@, #0x%x", reg, imm16), nil)
                }
                return ("movz", String(format: "%@, #0x%x, lsl #%u", reg, imm16, shift), nil)

            case 3: // MOVK
                let ops = shift == 0
                    ? String(format: "%@, #0x%x", reg, imm16)
                    : String(format: "%@, #0x%x, lsl #%u", reg, imm16, shift)
                return ("movk", ops, nil)

            default:
                return nil
            }
        }

        // Bitfield: SBFM / BFM / UBFM + LSL/LSR/ASR/UXT*/SXT* aliases (op1 == 0b110)
        if op1 == 0b110 {
            let is64 = (insn >> 31) != 0
            let opc = (insn >> 29) & 0x3
            let n = (insn >> 22) & 0x1
            guard (is64 && n == 1) || (!is64 && n == 0) else { return nil }
            let immr = (insn >> 16) & 0x3F
            let imms = (insn >> 10) & 0x3F
            let regSize: UInt32 = is64 ? 64 : 32
            if !is64 && (immr >= 32 || imms >= 32) { return nil }
            let maxBit = regSize - 1
            let rn = (insn >> 5) & 0x1F
            let rd = insn & 0x1F
            let rdStr = is64 ? reg64(rd) : reg32(rd)
            let rnStr = is64 ? reg64(rn) : reg32(rn)

            switch opc {
            case 0: // SBFM
                if imms == maxBit {
                    return ("asr", "\(rdStr), \(rnStr), #\(immr)", nil)
                }
                if immr == 0 && imms == 7 {
                    return ("sxtb", "\(rdStr), \(reg32(rn))", nil)
                }
                if immr == 0 && imms == 15 {
                    return ("sxth", "\(rdStr), \(reg32(rn))", nil)
                }
                if is64 && immr == 0 && imms == 31 {
                    return ("sxtw", "\(rdStr), \(reg32(rn))", nil)
                }
                if imms < immr {
                    return ("sbfiz", "\(rdStr), \(rnStr), #\(regSize - immr), #\(imms + 1)", nil)
                }
                return ("sbfx", "\(rdStr), \(rnStr), #\(immr), #\(imms - immr + 1)", nil)

            case 1: // BFM
                if imms < immr {
                    if rn == 31 {
                        return ("bfc", "\(rdStr), #\(regSize - immr), #\(imms + 1)", nil)
                    }
                    return ("bfi", "\(rdStr), \(rnStr), #\(regSize - immr), #\(imms + 1)", nil)
                }
                return ("bfxil", "\(rdStr), \(rnStr), #\(immr), #\(imms - immr + 1)", nil)

            case 2: // UBFM
                if imms == maxBit {
                    return ("lsr", "\(rdStr), \(rnStr), #\(immr)", nil)
                }
                if imms + 1 == immr {
                    return ("lsl", "\(rdStr), \(rnStr), #\(regSize - immr)", nil)
                }
                if !is64 && immr == 0 && imms == 7 {
                    return ("uxtb", "\(rdStr), \(reg32(rn))", nil)
                }
                if !is64 && immr == 0 && imms == 15 {
                    return ("uxth", "\(rdStr), \(reg32(rn))", nil)
                }
                if imms < immr {
                    return ("ubfiz", "\(rdStr), \(rnStr), #\(regSize - immr), #\(imms + 1)", nil)
                }
                return ("ubfx", "\(rdStr), \(rnStr), #\(immr), #\(imms - immr + 1)", nil)

            default:
                return nil
            }
        }

        // Extract: EXTR / ROR (op1 == 0b111)
        if op1 == 0b111 {
            let is64 = (insn >> 31) != 0
            let op21 = (insn >> 29) & 0x3
            let n = (insn >> 22) & 0x1
            let o0 = (insn >> 21) & 0x1
            guard op21 == 0, o0 == 0, (is64 && n == 1) || (!is64 && n == 0) else { return nil }
            let rm = (insn >> 16) & 0x1F
            let imms = (insn >> 10) & 0x3F
            if !is64 && imms >= 32 { return nil }
            let rn = (insn >> 5) & 0x1F
            let rd = insn & 0x1F
            let rdStr = is64 ? reg64(rd) : reg32(rd)
            let rnStr = is64 ? reg64(rn) : reg32(rn)
            let rmStr = is64 ? reg64(rm) : reg32(rm)
            if rn == rm {
                return ("ror", "\(rdStr), \(rnStr), #\(imms)", nil)
            }
            return ("extr", "\(rdStr), \(rnStr), \(rmStr), #\(imms)", nil)
        }

        return nil
    }

    // MARK: - Group 4: Loads & Stores

    private static func decodeLoadStore(
        _ insn: UInt32,
        pc: UInt64
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?)? {
        // 4A. Load/Store Exclusive & Ordered (bits 29..24 == 001000)
        if (insn & 0x3F000000) == 0x08000000 {
            return decodeLoadStoreExclusive(insn)
        }

        // 4B. Load Register (literal) (bits 29..27 == 011, 25..24 == 00)
        if (insn & 0x3B000000) == 0x18000000 {
            let opc = (insn >> 30) & 0x3
            let isSIMD = ((insn >> 26) & 1) != 0
            let delta = signExtend(UInt64((insn >> 5) & 0x7FFFF), bits: 19) << 2
            let target = UInt64(bitPattern: Int64(bitPattern: pc) &+ delta)
            let rt = insn & 0x1F
            if isSIMD {
                let reg: String
                switch opc {
                case 0: reg = "s\(rt)"
                case 1: reg = "d\(rt)"
                case 2: reg = "q\(rt)"
                default: return nil
                }
                return ("ldr", "\(reg), \(hexAddr(target))", nil)
            } else {
                switch opc {
                case 0: return ("ldr", "\(reg32(rt)), \(hexAddr(target))", nil)
                case 1: return ("ldr", "\(reg64(rt)), \(hexAddr(target))", nil)
                case 2: return ("ldrsw", "\(reg64(rt)), \(hexAddr(target))", nil)
                case 3: return ("prfm", String(format: "#0x%x, %@", rt, hexAddr(target)), nil)
                default: return nil
                }
            }
        }

        // 4C. Load/Store Pair (bits 29..27 == 101 -> (insn & 0x3A000000) == 0x28000000)
        if (insn & 0x3A000000) == 0x28000000 {
            let opc = (insn >> 30) & 0x3
            let isSIMD = ((insn >> 26) & 1) != 0
            let mode = (insn >> 23) & 0x3 // 0=NP, 1=post, 2=signed-offset, 3=pre
            let isLoad = ((insn >> 22) & 1) != 0
            let rt = insn & 0x1F
            let rn = (insn >> 5) & 0x1F
            let rt2 = (insn >> 10) & 0x1F

            let scale: Int64
            let rt1Str: String
            let rt2Str: String
            let mn: String

            if isSIMD {
                switch opc {
                case 0:
                    scale = 4; rt1Str = "s\(rt)"; rt2Str = "s\(rt2)"
                case 1:
                    scale = 8; rt1Str = "d\(rt)"; rt2Str = "d\(rt2)"
                case 2:
                    scale = 16; rt1Str = "q\(rt)"; rt2Str = "q\(rt2)"
                default:
                    return nil
                }
                mn = mode == 0 ? (isLoad ? "ldnp" : "stnp") : (isLoad ? "ldp" : "stp")
            } else {
                switch opc {
                case 0:
                    scale = 4; rt1Str = reg32(rt); rt2Str = reg32(rt2)
                    mn = mode == 0 ? (isLoad ? "ldnp" : "stnp") : (isLoad ? "ldp" : "stp")
                case 1:
                    guard isLoad, mode != 0 else { return nil }
                    scale = 4; rt1Str = reg64(rt); rt2Str = reg64(rt2)
                    mn = "ldpsw"
                case 2:
                    scale = 8; rt1Str = reg64(rt); rt2Str = reg64(rt2)
                    mn = mode == 0 ? (isLoad ? "ldnp" : "stnp") : (isLoad ? "ldp" : "stp")
                default:
                    return nil
                }
            }

            let imm7 = signExtend(UInt64((insn >> 15) & 0x7F), bits: 7) * scale
            let rnStr = reg64OrSP(rn)
            let addrOps: String
            switch mode {
            case 1:
                addrOps = "[\(rnStr)], \(formatSignedImm(imm7))"
            case 3:
                addrOps = "[\(rnStr), \(formatSignedImm(imm7))]!"
            default:
                addrOps = imm7 == 0 ? "[\(rnStr)]" : "[\(rnStr), \(formatSignedImm(imm7))]"
            }
            return (mn, "\(rt1Str), \(rt2Str), \(addrOps)", nil)
        }

        // 4D. Load/Store Register (unsigned immediate, unscaled, pre/post-index, register offset)
        if (insn & 0x3B000000) == 0x39000000 || (insn & 0x3B000000) == 0x38000000 {
            let isUnsignedImm = ((insn >> 24) & 1) != 0
            let size = (insn >> 30) & 0x3
            let isSIMD = ((insn >> 26) & 1) != 0
            let opc = (insn >> 22) & 0x3
            let rn = (insn >> 5) & 0x1F
            let rt = insn & 0x1F

            guard let (baseMn, unscaledMn, rtStr, scale) = decodeLoadStoreVariant(
                size: size,
                isSIMD: isSIMD,
                opc: opc,
                rt: rt
            ) else {
                return nil
            }
            let rnStr = reg64OrSP(rn)

            if isUnsignedImm {
                let imm = ((insn >> 10) & 0xFFF) << scale
                let addr = imm == 0 ? "[\(rnStr)]" : String(format: "[%@, #0x%x]", rnStr, imm)
                return (baseMn, "\(rtStr), \(addr)", nil)
            }

            let bit21 = (insn >> 21) & 1
            let modeBits = (insn >> 10) & 0x3

            if bit21 == 0 {
                let simm9 = signExtend(UInt64((insn >> 12) & 0x1FF), bits: 9)
                switch modeBits {
                case 0: // Unscaled immediate: LDUR / STUR
                    let addr = simm9 == 0 ? "[\(rnStr)]" : "[\(rnStr), \(formatSignedImm(simm9))]"
                    return (unscaledMn, "\(rtStr), \(addr)", nil)
                case 1: // Post-index
                    return (baseMn, "\(rtStr), [\(rnStr)], \(formatSignedImm(simm9))", nil)
                case 3: // Pre-index
                    return (baseMn, "\(rtStr), [\(rnStr), \(formatSignedImm(simm9))]!", nil)
                default:
                    return nil
                }
            } else if modeBits == 2 {
                // Register offset
                let rm = (insn >> 16) & 0x1F
                let option = (insn >> 13) & 0x7
                let sBit = (insn >> 12) & 1
                let rmIs64 = (option & 1) != 0
                let rmStr = rmIs64 ? reg64(rm) : reg32(rm)
                let extName: String
                switch option {
                case 2: extName = "uxtw"
                case 3: extName = "lsl"
                case 6: extName = "sxtw"
                case 7: extName = "sxtx"
                default: return nil
                }
                if option == 3 && sBit == 0 {
                    return (baseMn, "\(rtStr), [\(rnStr), \(rmStr)]", nil)
                }
                if sBit == 1 && scale > 0 {
                    return (baseMn, "\(rtStr), [\(rnStr), \(rmStr), \(extName) #\(scale)]", nil)
                }
                return (baseMn, "\(rtStr), [\(rnStr), \(rmStr), \(extName)]", nil)
            } else if !isSIMD && modeBits == 0 {
                // LSE Atomics (LDADD / SWP / CAS) when bit21 == 1
                return decodeAtomic(insn)
            }
        }

        return nil
    }

    private static func decodeLoadStoreVariant(
        size: UInt32,
        isSIMD: Bool,
        opc: UInt32,
        rt: UInt32
    ) -> (base: String, unscaled: String, reg: String, scale: UInt32)? {
        if isSIMD {
            let isLoad = (opc & 1) != 0
            let base = isLoad ? "ldr" : "str"
            let unscaled = isLoad ? "ldur" : "stur"
            if (opc & 2) != 0 {
                guard size == 0 else { return nil }
                return (base, unscaled, "q\(rt)", 4)
            }
            switch size {
            case 0: return (base, unscaled, "b\(rt)", 0)
            case 1: return (base, unscaled, "h\(rt)", 1)
            case 2: return (base, unscaled, "s\(rt)", 2)
            case 3: return (base, unscaled, "d\(rt)", 3)
            default: return nil
            }
        } else {
            switch (size, opc) {
            case (0, 0): return ("strb", "sturb", reg32(rt), 0)
            case (0, 1): return ("ldrb", "ldurb", reg32(rt), 0)
            case (0, 2): return ("ldrsb", "ldursb", reg64(rt), 0)
            case (0, 3): return ("ldrsb", "ldursb", reg32(rt), 0)
            case (1, 0): return ("strh", "sturh", reg32(rt), 1)
            case (1, 1): return ("ldrh", "ldurh", reg32(rt), 1)
            case (1, 2): return ("ldrsh", "ldursh", reg64(rt), 1)
            case (1, 3): return ("ldrsh", "ldursh", reg32(rt), 1)
            case (2, 0): return ("str", "stur", reg32(rt), 2)
            case (2, 1): return ("ldr", "ldur", reg32(rt), 2)
            case (2, 2): return ("ldrsw", "ldursw", reg64(rt), 2)
            case (3, 0): return ("str", "stur", reg64(rt), 3)
            case (3, 1): return ("ldr", "ldur", reg64(rt), 3)
            case (3, 2): return ("prfm", "prfum", String(format: "#0x%x", rt), 3)
            default: return nil
            }
        }
    }

    private static func decodeLoadStoreExclusive(
        _ insn: UInt32
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?)? {
        let size = (insn >> 30) & 0x3
        let o2 = (insn >> 23) & 0x1
        let L = (insn >> 22) & 0x1
        let o1 = (insn >> 21) & 0x1
        let rs = (insn >> 16) & 0x1F
        let o0 = (insn >> 15) & 0x1
        let rt2 = (insn >> 10) & 0x1F
        let rn = (insn >> 5) & 0x1F
        let rt = insn & 0x1F
        let rnStr = reg64OrSP(rn)

        // Compare-and-swap (CAS) lives in bits 29..24 == 001000 with o2 == 0, o1 == 1
        if (insn & 0x3FA07C00) == 0x08A07C00 {
            let isA = ((insn >> 22) & 1) != 0
            let isL = ((insn >> 15) & 1) != 0
            let suffix = (isA ? "a" : "") + (isL ? "l" : "")
            let sizeSuf = size == 0 ? "b" : (size == 1 ? "h" : "")
            let rsStr = size == 3 ? reg64(rs) : reg32(rs)
            let rtStr = size == 3 ? reg64(rt) : reg32(rt)
            return ("cas\(suffix)\(sizeSuf)", "\(rsStr), \(rtStr), [\(rnStr)]", nil)
        }

        let sizeSuf: String
        switch size {
        case 0: sizeSuf = "b"
        case 1: sizeSuf = "h"
        default: sizeSuf = ""
        }
        let rtStr = size == 3 ? reg64(rt) : reg32(rt)

        // Load-Acquire / Store-Release (o2 == 1, o1 == 0, o0 == 1)
        if o2 == 1 && o1 == 0 && o0 == 1 {
            let mn = L == 1 ? "ldar\(sizeSuf)" : "stlr\(sizeSuf)"
            return (mn, "\(rtStr), [\(rnStr)]", nil)
        }

        // Load/Store Exclusive single (o2 == 0, o1 == 0)
        if o2 == 0 && o1 == 0 {
            if L == 1 {
                let mn = o0 == 1 ? "ldaxr\(sizeSuf)" : "ldxr\(sizeSuf)"
                return (mn, "\(rtStr), [\(rnStr)]", nil)
            } else {
                let mn = o0 == 1 ? "stlxr\(sizeSuf)" : "stxr\(sizeSuf)"
                return (mn, "\(reg32(rs)), \(rtStr), [\(rnStr)]", nil)
            }
        }

        // Load/Store Exclusive pair (o2 == 0, o1 == 1, size >= 2)
        if o2 == 0 && o1 == 1 && size >= 2 {
            let rt2Str = size == 3 ? reg64(rt2) : reg32(rt2)
            if L == 1 {
                let mn = o0 == 1 ? "ldaxp" : "ldxp"
                return (mn, "\(rtStr), \(rt2Str), [\(rnStr)]", nil)
            } else {
                let mn = o0 == 1 ? "stlxp" : "stxp"
                return (mn, "\(reg32(rs)), \(rtStr), \(rt2Str), [\(rnStr)]", nil)
            }
        }

        return nil
    }

    private static func decodeAtomic(
        _ insn: UInt32
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?)? {
        let size = (insn >> 30) & 3
        let a = ((insn >> 23) & 1) != 0
        let r = ((insn >> 22) & 1) != 0
        let rs = (insn >> 16) & 0x1F
        let opc = (insn >> 12) & 0x7
        let rn = (insn >> 5) & 0x1F
        let rt = insn & 0x1F
        let is64 = (size == 3)
        let rsStr = is64 ? reg64(rs) : reg32(rs)
        let rtStr = is64 ? reg64(rt) : reg32(rt)
        let rnStr = reg64OrSP(rn)
        let al = (a ? "a" : "") + (r ? "l" : "")
        let szSuf = size == 0 ? "b" : (size == 1 ? "h" : "")

        if (insn & 0x3F20FC00) == 0x38208000 {
            return ("swp\(al)\(szSuf)", "\(rsStr), \(rtStr), [\(rnStr)]", nil)
        }
        guard (insn & 0x3F208C00) == 0x38200000 else { return nil }
        let baseOps = ["add", "clr", "eor", "set", "smax", "smin", "umax", "umin"]
        let base = baseOps[Int(opc)]
        if rt == 31 && !a {
            return ("st\(base)\(r ? "l" : "")\(szSuf)", "\(rsStr), [\(rnStr)]", nil)
        }
        return ("ld\(base)\(al)\(szSuf)", "\(rsStr), \(rtStr), [\(rnStr)]", nil)
    }

    // MARK: - Group 5: Data Processing - Register

    private static func decodeDataProcessingRegister(
        _ insn: UInt32
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?)? {
        let is64 = (insn >> 31) != 0
        let op0 = (insn >> 30) & 1
        let op1 = (insn >> 28) & 1
        let op2 = (insn >> 21) & 0xF
        let rd = insn & 0x1F
        let rn = (insn >> 5) & 0x1F
        let rm = (insn >> 16) & 0x1F

        // Logical (shifted register): op1 == 0 && (op2 & 0b1000) == 0
        if op1 == 0 && (op2 & 0b1000) == 0 {
            let opc = (insn >> 29) & 0x3
            let shift = (insn >> 22) & 0x3
            let nBit = (insn >> 21) & 0x1
            let imm6 = (insn >> 10) & 0x3F
            if !is64 && imm6 >= 32 { return nil }

            let rdStr = is64 ? reg64(rd) : reg32(rd)
            let rnStr = is64 ? reg64(rn) : reg32(rn)
            let rmStr = is64 ? reg64(rm) : reg32(rm)
            let shiftSuffix = imm6 == 0 ? "" : ", \(shiftNames[Int(shift)]) #\(imm6)"

            // Aliases
            if opc == 1 && nBit == 0 && rn == 31 && shift == 0 && imm6 == 0 {
                return ("mov", "\(rdStr), \(rmStr)", nil)
            }
            if opc == 1 && nBit == 1 && rn == 31 {
                return ("mvn", "\(rdStr), \(rmStr)\(shiftSuffix)", nil)
            }
            if opc == 3 && nBit == 0 && rd == 31 {
                return ("tst", "\(rnStr), \(rmStr)\(shiftSuffix)", nil)
            }

            let mn: String
            switch (opc, nBit) {
            case (0, 0): mn = "and"
            case (0, 1): mn = "bic"
            case (1, 0): mn = "orr"
            case (1, 1): mn = "orn"
            case (2, 0): mn = "eor"
            case (2, 1): mn = "eon"
            case (3, 0): mn = "ands"
            default: mn = "bics"
            }
            return (mn, "\(rdStr), \(rnStr), \(rmStr)\(shiftSuffix)", nil)
        }

        // Add/Subtract (shifted register): op1 == 0 && (op2 & 0b1001) == 0b1000
        if op1 == 0 && (op2 & 0b1001) == 0b1000 {
            let isSub = op0 != 0
            let setsFlags = ((insn >> 29) & 1) != 0
            let shift = (insn >> 22) & 0x3
            guard shift != 3 else { return nil }
            let imm6 = (insn >> 10) & 0x3F
            if !is64 && imm6 >= 32 { return nil }

            let rdStr = is64 ? reg64(rd) : reg32(rd)
            let rnStr = is64 ? reg64(rn) : reg32(rn)
            let rmStr = is64 ? reg64(rm) : reg32(rm)
            let shiftSuffix = imm6 == 0 ? "" : ", \(shiftNames[Int(shift)]) #\(imm6)"

            if setsFlags && rd == 31 {
                let mn = isSub ? "cmp" : "cmn"
                return (mn, "\(rnStr), \(rmStr)\(shiftSuffix)", nil)
            }
            if isSub && rn == 31 {
                let mn = setsFlags ? "negs" : "neg"
                return (mn, "\(rdStr), \(rmStr)\(shiftSuffix)", nil)
            }
            let mn = isSub ? (setsFlags ? "subs" : "sub") : (setsFlags ? "adds" : "add")
            return (mn, "\(rdStr), \(rnStr), \(rmStr)\(shiftSuffix)", nil)
        }

        // Add/Subtract (extended register): op1 == 0 && (op2 & 0b1001) == 0b1001
        if op1 == 0 && (op2 & 0b1001) == 0b1001 {
            let isSub = op0 != 0
            let setsFlags = ((insn >> 29) & 1) != 0
            let opt = (insn >> 22) & 0x3
            guard opt == 0 else { return nil }
            let option = Int((insn >> 13) & 0x7)
            let imm3 = (insn >> 10) & 0x7
            guard imm3 <= 4 else { return nil }

            let rnStr = is64 ? reg64OrSP(rn) : reg32OrWSP(rn)
            let rmIs64 = is64 && (option == 3 || option == 7)
            let rmStr = rmIs64 ? reg64(rm) : reg32(rm)
            let extName = extendNames[option]
            let extSuffix = imm3 == 0 ? ", \(extName)" : ", \(extName) #\(imm3)"

            if setsFlags && rd == 31 {
                let mn = isSub ? "cmp" : "cmn"
                return (mn, "\(rnStr), \(rmStr)\(extSuffix)", nil)
            }
            let rdStr = setsFlags
                ? (is64 ? reg64(rd) : reg32(rd))
                : (is64 ? reg64OrSP(rd) : reg32OrWSP(rd))
            let mn = isSub ? (setsFlags ? "subs" : "sub") : (setsFlags ? "adds" : "add")
            return (mn, "\(rdStr), \(rnStr), \(rmStr)\(extSuffix)", nil)
        }

        // Add/Subtract (with carry): op1 == 1 && op2 == 0b0000
        if op1 == 1 && op2 == 0b0000 && ((insn >> 10) & 0x3F) == 0 {
            let isSub = op0 != 0
            let setsFlags = ((insn >> 29) & 1) != 0
            let rdStr = is64 ? reg64(rd) : reg32(rd)
            let rnStr = is64 ? reg64(rn) : reg32(rn)
            let rmStr = is64 ? reg64(rm) : reg32(rm)
            if isSub && rn == 31 {
                return (setsFlags ? "ngcs" : "ngc", "\(rdStr), \(rmStr)", nil)
            }
            let mn = isSub ? (setsFlags ? "sbcs" : "sbc") : (setsFlags ? "adcs" : "adc")
            return (mn, "\(rdStr), \(rnStr), \(rmStr)", nil)
        }

        // Conditional compare (register / immediate): op1 == 1 && op2 == 0b0010
        if op1 == 1 && op2 == 0b0010 && ((insn >> 10) & 1) == 0 && ((insn >> 4) & 1) == 0 {
            let isSub = op0 != 0
            let isImm = ((insn >> 11) & 1) != 0
            let cond = conditionCodes[Int((insn >> 12) & 0xF)]
            let nzcv = insn & 0xF
            let rnStr = is64 ? reg64(rn) : reg32(rn)
            let mn = isSub ? "ccmp" : "ccmn"
            let second = isImm ? String(format: "#0x%x", rm) : (is64 ? reg64(rm) : reg32(rm))
            return (mn, "\(rnStr), \(second), #\(nzcv), \(cond)", nil)
        }

        // Conditional select: op1 == 1 && op2 == 0b0100
        if op1 == 1 && op2 == 0b0100 && ((insn >> 11) & 1) == 0 {
            let opBit = (insn >> 30) & 1
            let op2Bit = (insn >> 10) & 1
            let condIdx = Int((insn >> 12) & 0xF)
            let cond = conditionCodes[condIdx]
            let invCond = conditionCodes[condIdx ^ 1]
            let rdStr = is64 ? reg64(rd) : reg32(rd)
            let rnStr = is64 ? reg64(rn) : reg32(rn)
            let rmStr = is64 ? reg64(rm) : reg32(rm)

            if opBit == 0 && op2Bit == 1 && rn == 31 && rm == 31 && condIdx < 14 {
                return ("cset", "\(rdStr), \(invCond)", nil)
            }
            if opBit == 1 && op2Bit == 0 && rn == 31 && rm == 31 && condIdx < 14 {
                return ("csetm", "\(rdStr), \(invCond)", nil)
            }
            if opBit == 0 && op2Bit == 1 && rn == rm && rn != 31 && condIdx < 14 {
                return ("cinc", "\(rdStr), \(rnStr), \(invCond)", nil)
            }
            if opBit == 1 && op2Bit == 0 && rn == rm && rn != 31 && condIdx < 14 {
                return ("cinv", "\(rdStr), \(rnStr), \(invCond)", nil)
            }
            if opBit == 1 && op2Bit == 1 && rn == rm && rn != 31 && condIdx < 14 {
                return ("cneg", "\(rdStr), \(rnStr), \(invCond)", nil)
            }
            let mn: String
            switch (opBit, op2Bit) {
            case (0, 0): mn = "csel"
            case (0, 1): mn = "csinc"
            case (1, 0): mn = "csinv"
            default: mn = "csneg"
            }
            return (mn, "\(rdStr), \(rnStr), \(rmStr), \(cond)", nil)
        }

        // Data processing (2-source & 1-source & PAC): op1 == 1 && op2 == 0b0110
        if op1 == 1 && op2 == 0b0110 {
            let sBit = (insn >> 29) & 1
            guard sBit == 0 else { return nil }
            let opcode = (insn >> 10) & 0x3F
            let rdStr = is64 ? reg64(rd) : reg32(rd)
            let rnStr = is64 ? reg64(rn) : reg32(rn)
            let rmStr = is64 ? reg64(rm) : reg32(rm)

            if op0 == 0 {
                // 2-source
                switch opcode {
                case 0x02: return ("udiv", "\(rdStr), \(rnStr), \(rmStr)", nil)
                case 0x03: return ("sdiv", "\(rdStr), \(rnStr), \(rmStr)", nil)
                case 0x08: return ("lsl", "\(rdStr), \(rnStr), \(rmStr)", nil)
                case 0x09: return ("lsr", "\(rdStr), \(rnStr), \(rmStr)", nil)
                case 0x0A: return ("asr", "\(rdStr), \(rnStr), \(rmStr)", nil)
                case 0x0B: return ("ror", "\(rdStr), \(rnStr), \(rmStr)", nil)
                default: return nil
                }
            } else {
                // 1-source & ARMv8.3 PAC
                let op2Field = (insn >> 16) & 0x1F
                if op2Field == 0 {
                    switch opcode {
                    case 0x00: return ("rbit", "\(rdStr), \(rnStr)", nil)
                    case 0x01: return ("rev16", "\(rdStr), \(rnStr)", nil)
                    case 0x02: return (is64 ? "rev32" : "rev", "\(rdStr), \(rnStr)", nil)
                    case 0x03 where is64: return ("rev", "\(rdStr), \(rnStr)", nil)
                    case 0x04: return ("clz", "\(rdStr), \(rnStr)", nil)
                    case 0x05: return ("cls", "\(rdStr), \(rnStr)", nil)
                    default: return nil
                    }
                } else if is64 && op2Field == 1 {
                    if opcode == 0x10 && rn == 31 { return ("xpaci", reg64(rd), nil) }
                    if opcode == 0x11 && rn == 31 { return ("xpacd", reg64(rd), nil) }
                    if (opcode & 0x30) == 0 {
                        let zBit = (opcode >> 3) & 1
                        let keyOp = opcode & 7
                        if zBit == 0 {
                            let names = ["pacia", "pacib", "pacda", "pacdb", "autia", "autib", "autda", "autdb"]
                            return (names[Int(keyOp)], "\(reg64(rd)), \(reg64OrSP(rn))", nil)
                        } else if rn == 31 {
                            let zNames = ["paciza", "pacizb", "pacdza", "pacdzb", "autiza", "autizb", "autdza", "autdzb"]
                            return (zNames[Int(keyOp)], reg64(rd), nil)
                        }
                    }
                }
            }
        }

        // Data processing (3-source): MADD / MSUB / MUL / SMULL / UMULL / SMULH / UMULH
        if op1 == 1 && (op2 & 0b1000) != 0 {
            let op31 = (insn >> 21) & 0x7
            let o0 = (insn >> 15) & 0x1
            let ra = (insn >> 10) & 0x1F
            let rdStr = is64 ? reg64(rd) : reg32(rd)
            let rnStr = is64 ? reg64(rn) : reg32(rn)
            let rmStr = is64 ? reg64(rm) : reg32(rm)
            let raStr = is64 ? reg64(ra) : reg32(ra)

            switch (op31, o0) {
            case (0, 0):
                if ra == 31 { return ("mul", "\(rdStr), \(rnStr), \(rmStr)", nil) }
                return ("madd", "\(rdStr), \(rnStr), \(rmStr), \(raStr)", nil)
            case (0, 1):
                if ra == 31 { return ("mneg", "\(rdStr), \(rnStr), \(rmStr)", nil) }
                return ("msub", "\(rdStr), \(rnStr), \(rmStr), \(raStr)", nil)
            case (1, 0) where is64:
                if ra == 31 { return ("smull", "\(reg64(rd)), \(reg32(rn)), \(reg32(rm))", nil) }
                return ("smaddl", "\(reg64(rd)), \(reg32(rn)), \(reg32(rm)), \(reg64(ra))", nil)
            case (1, 1) where is64:
                if ra == 31 { return ("smnegl", "\(reg64(rd)), \(reg32(rn)), \(reg32(rm))", nil) }
                return ("smsubl", "\(reg64(rd)), \(reg32(rn)), \(reg32(rm)), \(reg64(ra))", nil)
            case (2, 0) where is64:
                return ("smulh", "\(reg64(rd)), \(reg64(rn)), \(reg64(rm))", nil)
            case (5, 0) where is64:
                if ra == 31 { return ("umull", "\(reg64(rd)), \(reg32(rn)), \(reg32(rm))", nil) }
                return ("umaddl", "\(reg64(rd)), \(reg32(rn)), \(reg32(rm)), \(reg64(ra))", nil)
            case (5, 1) where is64:
                if ra == 31 { return ("umnegl", "\(reg64(rd)), \(reg32(rn)), \(reg32(rm))", nil) }
                return ("umsubl", "\(reg64(rd)), \(reg32(rn)), \(reg32(rm)), \(reg64(ra))", nil)
            case (6, 0) where is64:
                return ("umulh", "\(reg64(rd)), \(reg64(rn)), \(reg64(rm))", nil)
            default:
                return nil
            }
        }

        return nil
    }

    // MARK: - Group 6: Scalar Floating-Point & Common SIMD

    private static func decodeFloatingPointAndSIMD(
        _ insn: UInt32
    ) -> (mnemonic: String, operands: String, branchTarget: UInt64?)? {
        // Common SIMD vector zero/move idioms emitted by Clang/Swift
        // MOV Vd.16b, Vn.16b (ORR Vd.16b, Vn.16b, Vn.16b)
        if (insn & 0xBFE0FC00) == 0x0EA01C00 {
            let q = ((insn >> 30) & 1) != 0
            let rm = (insn >> 16) & 0x1F
            let rn = (insn >> 5) & 0x1F
            let rd = insn & 0x1F
            let arr = q ? "16b" : "8b"
            if rn == rm {
                return ("mov", "v\(rd).\(arr), v\(rn).\(arr)", nil)
            }
            return ("orr", "v\(rd).\(arr), v\(rn).\(arr), v\(rm).\(arr)", nil)
        }
        // MOVI Vd.2d / 16b, #0
        if (insn & 0xBFFFFC00) == 0x2F00E400 {
            let q = ((insn >> 30) & 1) != 0
            let rd = insn & 0x1F
            return ("movi", q ? "v\(rd).2d, #0x0" : "d\(rd), #0x0", nil)
        }

        // FP data-processing (3-source): FMADD / FMSUB / FNMADD / FNMSUB (bits 31..24 == 00011111)
        if (insn & 0xFF000000) == 0x1F000000 {
            let ftype3 = (insn >> 22) & 3
            if ftype3 != 2 {
                let fp3 = ftype3 == 0 ? "s" : (ftype3 == 1 ? "d" : "h")
                let o1 = (insn >> 21) & 1
                let o0 = (insn >> 15) & 1
                let rm3 = (insn >> 16) & 0x1F
                let ra3 = (insn >> 10) & 0x1F
                let rn3 = (insn >> 5) & 0x1F
                let rd3 = insn & 0x1F
                let mn: String
                switch (o1, o0) {
                case (0, 0): mn = "fmadd"
                case (0, 1): mn = "fmsub"
                case (1, 0): mn = "fnmadd"
                default: mn = "fnmsub"
                }
                return (mn, "\(fp3)\(rd3), \(fp3)\(rn3), \(fp3)\(rm3), \(fp3)\(ra3)", nil)
            }
        }

        // Scalar Floating-Point instructions: bits 28..24 == 11110, bit 30 == 0
        guard (insn & 0x5F000000) == 0x1E000000 else { return nil }

        let sf = (insn >> 31) & 1
        let sBit = (insn >> 29) & 1
        guard sBit == 0 else { return nil }
        let ftype = (insn >> 22) & 3
        let fpPrefix: String
        switch ftype {
        case 0: fpPrefix = "s"
        case 1: fpPrefix = "d"
        case 3: fpPrefix = "h"
        default: fpPrefix = "d"
        }

        let rd = insn & 0x1F
        let rn = (insn >> 5) & 0x1F
        let rm = (insn >> 16) & 0x1F
        let bit21 = (insn >> 21) & 1

        if bit21 == 1 {
            // Conversion between FP and integer / FMOV GPR <-> FP: bits 15..10 == 000000
            if (insn & 0x0000FC00) == 0 {
                let rmode = (insn >> 19) & 3
                let opcode = (insn >> 16) & 7
                let gprD = sf == 1 ? reg64(rd) : reg32(rd)
                let gprN = sf == 1 ? reg64(rn) : reg32(rn)
                let fpD = "\(fpPrefix)\(rd)"
                let fpN = "\(fpPrefix)\(rn)"

                switch (rmode, opcode) {
                case (0, 2): return ("scvtf", "\(fpD), \(gprN)", nil)
                case (0, 3): return ("ucvtf", "\(fpD), \(gprN)", nil)
                case (3, 0): return ("fcvtzs", "\(gprD), \(fpN)", nil)
                case (3, 1): return ("fcvtzu", "\(gprD), \(fpN)", nil)
                case (0, 0): return ("fcvtns", "\(gprD), \(fpN)", nil)
                case (0, 1): return ("fcvtnu", "\(gprD), \(fpN)", nil)
                case (0, 4): return ("fcvtas", "\(gprD), \(fpN)", nil)
                case (0, 5): return ("fcvtau", "\(gprD), \(fpN)", nil)
                case (1, 0): return ("fcvtps", "\(gprD), \(fpN)", nil)
                case (2, 0): return ("fcvtms", "\(gprD), \(fpN)", nil)
                case (0, 6): return ("fmov", "\(gprD), \(fpN)", nil)
                case (0, 7): return ("fmov", "\(fpD), \(gprN)", nil)
                case (1, 6) where ftype == 2 && sf == 1:
                    return ("fmov", "\(reg64(rd)), v\(rn).d[1]", nil)
                case (1, 7) where ftype == 2 && sf == 1:
                    return ("fmov", "v\(rd).d[1], \(reg64(rn))", nil)
                default:
                    return nil
                }
            }

            guard sf == 0, ftype != 2 else { return nil }
            let lowBits = (insn >> 10) & 0x3

            // FP data-processing (2-source): bits 11..10 == 10
            if lowBits == 2 {
                let opcode = (insn >> 12) & 0xF
                let mn: String
                switch opcode {
                case 0: mn = "fmul"
                case 1: mn = "fdiv"
                case 2: mn = "fadd"
                case 3: mn = "fsub"
                case 4: mn = "fmax"
                case 5: mn = "fmin"
                case 6: mn = "fmaxnm"
                case 7: mn = "fminnm"
                case 8: mn = "fnmul"
                default: return nil
                }
                return (mn, "\(fpPrefix)\(rd), \(fpPrefix)\(rn), \(fpPrefix)\(rm)", nil)
            }

            // FP conditional select: bits 11..10 == 11
            if lowBits == 3 {
                let cond = conditionCodes[Int((insn >> 12) & 0xF)]
                return ("fcsel", "\(fpPrefix)\(rd), \(fpPrefix)\(rn), \(fpPrefix)\(rm), \(cond)", nil)
            }

            // FP compare: bits 13..10 == 1000
            if (insn & 0x00003C00) == 0x00002000 && (insn & 0x7) == 0 {
                let opc = (insn >> 3) & 0x3
                let mn = (opc & 2) != 0 ? "fcmpe" : "fcmp"
                let rhs = (opc & 1) != 0 ? "#0.0" : "\(fpPrefix)\(rm)"
                return (mn, "\(fpPrefix)\(rn), \(rhs)", nil)
            }

            // FP immediate move: bits 12..10 == 100, rn == 0
            if (insn & 0x00001FE0) == 0x00001000 {
                let imm8 = (insn >> 13) & 0xFF
                let val = decodeFPImm8(imm8)
                return ("fmov", String(format: "%@%u, #%g", fpPrefix, rd, val), nil)
            }

            // FP data-processing (1-source): bits 14..10 == 10000
            if (insn & 0x00007C00) == 0x00004000 {
                let opcode = (insn >> 15) & 0x3F
                switch opcode {
                case 0x00: return ("fmov", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x01: return ("fabs", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x02: return ("fneg", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x03: return ("fsqrt", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x04: return ("fcvt", "s\(rd), \(fpPrefix)\(rn)", nil)
                case 0x05: return ("fcvt", "d\(rd), \(fpPrefix)\(rn)", nil)
                case 0x07: return ("fcvt", "h\(rd), \(fpPrefix)\(rn)", nil)
                case 0x08: return ("frintn", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x09: return ("frintp", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x0A: return ("frintm", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x0B: return ("frintz", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x0C: return ("frinta", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x0E: return ("frintx", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                case 0x0F: return ("frinti", "\(fpPrefix)\(rd), \(fpPrefix)\(rn)", nil)
                default: return nil
                }
            }
        }

        return nil
    }

    // MARK: - Low-Level ARM64 Bit Helpers

    static func decodeBitMasks(n: UInt32, imms: UInt32, immr: UInt32, regSize: Int) -> UInt64? {
        if regSize == 32 && n != 0 { return nil }
        let combined = (n << 6) | (~imms & 0x3F)
        let len = 31 - combined.leadingZeroBitCount
        guard len >= 1 else { return nil }
        let esize = 1 << len
        guard esize <= regSize else { return nil }
        let levels = UInt32(esize - 1)
        let s = imms & levels
        let r = immr & levels
        if s == levels { return nil }

        let onesCount = Int(s + 1)
        let elemMask: UInt64 = (esize == 64) ? UInt64.max : ((UInt64(1) << esize) - 1)
        let welem: UInt64 = (onesCount == 64) ? UInt64.max : ((UInt64(1) << onesCount) - 1)
        let rot: UInt64
        if r == 0 {
            rot = welem
        } else {
            let rInt = Int(r)
            rot = ((welem >> rInt) | (welem << (esize - rInt))) & elemMask
        }

        var result: UInt64 = 0
        var bit = 0
        while bit < regSize {
            result |= (rot << bit)
            bit += esize
        }
        return result
    }

    private static func decodeFPImm8(_ imm8: UInt32) -> Double {
        let sign = ((imm8 >> 7) & 1) != 0 ? -1.0 : 1.0
        let expBits = Int((imm8 >> 4) & 0x7)
        let exp = ((expBits ^ 0x4) - 4) // range -3..4
        let frac = Double(imm8 & 0xF) / 16.0
        return sign * (1.0 + frac) * pow(2.0, Double(exp))
    }

    private static func formatSystemRegister(
        op0: UInt32,
        op1: UInt32,
        crn: UInt32,
        crm: UInt32,
        op2: UInt32
    ) -> String {
        switch (op0, op1, crn, crm, op2) {
        case (3, 3, 13, 0, 2): return "tpidr_el0"
        case (3, 3, 13, 0, 3): return "tpidrro_el0"
        case (3, 3, 4, 2, 0): return "nzcv"
        case (3, 3, 4, 2, 1): return "daif"
        case (3, 3, 4, 4, 0): return "fpcr"
        case (3, 3, 4, 4, 1): return "fpsr"
        case (3, 3, 14, 0, 0): return "cntfrq_el0"
        case (3, 3, 14, 0, 1): return "cntpct_el0"
        case (3, 3, 14, 0, 2): return "cntvct_el0"
        case (3, 3, 0, 0, 1): return "ctr_el0"
        case (3, 3, 0, 0, 7): return "dczid_el0"
        default:
            return "s\(op0)_\(op1)_c\(crn)_c\(crm)_\(op2)"
        }
    }

    private static func signExtend(_ value: UInt64, bits: Int) -> Int64 {
        let shift = 64 - bits
        return Int64(bitPattern: value << shift) >> shift
    }

    private static func reg64(_ r: UInt32) -> String {
        r == 31 ? "xzr" : "x\(r)"
    }

    private static func reg64OrSP(_ r: UInt32) -> String {
        r == 31 ? "sp" : "x\(r)"
    }

    private static func reg32(_ r: UInt32) -> String {
        r == 31 ? "wzr" : "w\(r)"
    }

    private static func reg32OrWSP(_ r: UInt32) -> String {
        r == 31 ? "wsp" : "w\(r)"
    }

    private static func hexAddr(_ value: UInt64) -> String {
        String(format: "0x%llx", value)
    }

    private static func formatSignedImm(_ value: Int64) -> String {
        if value < 0 {
            return String(format: "#-0x%llx", UInt64(-value))
        }
        return String(format: "#0x%llx", UInt64(value))
    }
}
